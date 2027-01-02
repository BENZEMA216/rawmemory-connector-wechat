"""Read a bounded, revocable view of this device's group-chat receipts.

The private avatar file contains no text or names. A token can be used only
in conjunction with a still-visible, matching receipt, never on its own.
"""
from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import stat
import unicodedata
from dataclasses import dataclass, replace
from pathlib import Path

import group_veto as guard
import local_archive as archive
import notification_plan as plan
import notification_source as source
import restore_notifications as restore
import sidebar_previews as side
from context_collectors.capture_audit import _read_index
from context_collectors.runtime import default_device_id
from context_hub import replay_guards
from context_hub.models import now_ms
from context_hub.privacy import resolve_privacy_tier
from context_hub.raw_log import RawLog
from sender_evidence import Signal

DAY = 86_400_000
LOOKBACK = 30 * DAY
MAX_ROWS = 8192
MAX_BYTES = 24 * 1024 * 1024
HEX = re.compile(r"[0-9a-f]{64}")
CHANNELS = {
    ("visible_message", "wechat-vision-ocr", "apple_vision_ocr_native_app"): "screen",
    ("notification_message", plan.CONNECTOR, "macos_notification_ax_native_app"): "notification",
    ("notification_message", plan.CONNECTOR, plan.MODE): "catchup",
    (side.KIND, side.CONNECTOR, side.MODE): "sidebar",
    ("message", archive.CONNECTOR, archive.MODE): "archive",
}
REVIEW_KINDS = {key[0] for key in CHANNELS} | {"message_recall"}
CONTROLS = (
    "personal_mode.json", "plugins/plugins_state.json", "builtin_modules_config.json",
    "privacy_pause.json", "privacy_pause_history.json", "inbox/chat/chat_allowlist.json",
    "plugin_configs/" + source.PLUGIN + ".json", "raw/_tombstones.jsonl", "raw/_privacy_overrides.jsonl",
)


@dataclass(frozen=True, repr=False)
class Entry:
    signal: Signal
    title: str
    own: bool = False
    original: str = ""
    no_guess: bool = False


@dataclass(frozen=True, repr=False)
class Window:
    entries: tuple[Entry, ...]
    limited: bool
    links: str


def _stamp(root: Path) -> tuple:
    stamp = []
    for name in CONTROLS:
        path = root / name
        if not os.path.lexists(path):
            stamp.append(None)
            continue
        info = source.local_file(path)
        stamp.append((info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))
    # Losing, replacing or clearing the links invalidates an in-flight lookup.
    # A *preexisting* unreadable/unsafe sidecar still allows direct evidence.
    path = _ledger_path(root)
    for folder in (path.parent.parent, path.parent):
        try:
            info = folder.lstat()
            stamp.append((info.st_dev, info.st_ino, info.st_mode, info.st_uid))
        except FileNotFoundError:
            stamp.append(None)
    try:
        info = path.lstat()
        stamp.append((info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns))
    except FileNotFoundError:
        stamp.append(None)
    return tuple(stamp)


def _ledger_path(root):
    return root / "plugin_state" / source.PLUGIN / "sender_links.json"


def _links(root: Path, now: int):
    path = _ledger_path(root)
    if not os.path.lexists(path):
        return "empty", b"", {}
    try:
        for parent in (path.parent.parent, path.parent):
            info = parent.lstat()
            if (not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o022
                    or parent != parent.resolve()):
                raise ValueError
        info = source.local_file(path)
        if stat.S_IMODE(info.st_mode) != 0o600 or info.st_size > 1_048_576:
            raise ValueError
        data = source.strict_json(path)
        if (set(data) != {"salt", "version", "rows"} or type(data["version"]) is not int
                or data["version"] != 1 or not HEX.fullmatch(data["salt"])
                or not isinstance(data["rows"], list) or len(data["rows"]) > 4096):
            raise ValueError
        salt = bytes.fromhex(data["salt"])
        result = {}
        for item in data["rows"]:
            if (not isinstance(item, dict) or set(item) != {"avatar", "key", "at"}
                    or not HEX.fullmatch(item["avatar"]) or not HEX.fullmatch(item["key"])
                    or type(item["at"]) is not int or not 0 < item["at"] <= now
                    or item["key"] in result):
                raise ValueError
            result[item["key"]] = (item["at"], item["avatar"])
        return "ok", salt, result
    except (ValueError, OSError, KeyError, TypeError, RecursionError):
        # Keep direct records available without using a single damaged link.
        return "unavailable", b"", {}


def _avatar(ledger, source_id: str, observed: int) -> str:
    _, salt, records = ledger
    if not records:
        return ""
    data = f"receipt\x1f{source_id}\x1f{observed}".encode()
    token = hmac.digest(salt, data, hashlib.sha256).hex()
    at, avatar = records.get(token, (0, ""))
    return avatar if at == observed and avatar != "0" * 64 else ""


def _excluded(settings: dict) -> tuple[set[str], set[str]]:
    # Restrictive aliases work in both directions, across old and new
    # settings. They are never used to join a pair of rooms.
    identifiers = set()

    def keys(text):
        if re.fullmatch(r"wx_amb_[0-9a-f]{12}", text, re.IGNORECASE):
            identifiers.add(text.lower())
        text = text.replace("\ufe0f", "").replace("\ufe0e", "")
        return source.restriction_keys(text) | {source.compact_mixed(text), source.sid(text), source.legacy_sid(text)}

    denied = set()
    for label in settings["excluded"]:
        denied.update(keys(label))
    edges = {}
    for field in ("bindings", "legacy_bindings", "names", "legacy_names"):
        for a, b in settings[field].items():
            if not a or not b:
                continue
            pair = keys(a) | keys(b)
            for alias in pair:
                edges.setdefault(alias, set()).update(pair)
    pending = list(denied)
    while pending:
        for linked in edges.get(pending.pop(), ()):
            if linked not in denied:
                denied.add(linked)
                pending.append(linked)
    # Only an explicitly referenced opaque ID needs variant enumeration.
    # Generated IDs for a named denial already have a selector-free name.
    return denied, denied & identifiers


def _denied_spelling(title, excluded):
    # An owner may have excluded a session ID without saving its display
    # name. Match emoji presentation variants only to veto, never to join.
    if not excluded:
        return False
    variants = [""]
    for c in source.key(title):
        if c in "\ufe0e\ufe0f":
            continue
        variants = [v + c for v in variants]
        if not c.isascii() and (unicodedata.category(c) in {"So", "Sk"} or c in "™‼⁉↔↕↖↗↘↙↩↪"):
            # Bound the cross-product only if an opaque ID is actually at
            # stake. Six symbols include family clusters with decorations.
            if len(variants) > 243:
                return True
            variants.extend([v + selector for v in variants for selector in ("\ufe0e", "\ufe0f")])
    return any(source.sid(v) in excluded or source.legacy_sid(v) in excluded for v in variants)


def _safe_title(sid, title, restrictions):
    excluded, identifiers = restrictions
    if not (isinstance(sid, str) and archive.SESSION_ID_RE.fullmatch(sid)
            and isinstance(title, str) and 0 < len(title) <= 256 and title.strip()
            and guard.printable(title)):
        return False
    for value in (sid, title):
        value = value.replace("\ufe0f", "").replace("\ufe0e", "")
        labels = source.restriction_keys(value) | {source.compact_mixed(value), source.sid(value), source.legacy_sid(value)}
        if labels & excluded:
            return False
    return not _denied_spelling(title, identifiers)


def _safe_privacy(row, event, rules, overrides):
    privacy = event["privacy"]
    tags = privacy.get("pii_tags", [])
    tier = row["privacy_tier"]
    if (tier not in {"shareable", "local_only"} or privacy.get("tier") != tier
            or not isinstance(tags, list) or set(tags) - {"unlisted_im_chat"}
            or type(privacy.get("locked", False)) is not bool
            or (privacy.get("locked") and "unlisted_im_chat" not in tags)):
        return False
    decision = overrides.get(row["id"])
    if decision and (decision["tier"] != tier or decision.get("lock")
                     or (tier == "local_only" and decision.get("lock") is not False)):
        return False
    effective, tags = resolve_privacy_tier(event, rules)
    return effective != "redacted" and not (set(tags) - {"unlisted_im_chat"})


def _plain(row, event, channel, settings, room, ledger, now):
    ctx, content, privacy = event["context"], event["content"], event["privacy"]
    text, actor, at = content["text"], row["actor"], row["t_start"]
    title, sid = ctx["session_name"], ctx["session_id"]
    if (not isinstance(text, str) or not text.strip() or len(text) > 4096 or text != row["body_text"]
            or not isinstance(actor, str) or len(actor) > 128 or not guard.printable(actor)
            or ctx.get("platform") != "wechat" or ctx.get("message_state", "active") != "active"
            or ctx.get("recalled", False) is not False or ctx.get("recall_actor")
            or ctx.get("is_reply") or ctx.get("attachments") or ctx.get("quote_text")
            or ctx.get("reply_to") or ctx.get("reply_to_id") or content.get("url")
            or source.RECALL.search(text) or source.DRAFT.search(text) or source.NON_TEXT.search(text)
            or source.MASKED.fullmatch(text.strip()) or archive._contains_credentials(title, actor, text)):
        return None
    if channel in {"sidebar", "catchup", "archive"} and (
        privacy.get("device_bound") is not True or privacy.get("locked") is not True
        or row["privacy_tier"] != "local_only"
    ):
        return None
    avatar, end, own = "", 0, False
    truncated = bool(side.ELLIPSIS.search(text))
    receipt = row["source_id"]
    if channel == "sidebar":
        if (actor != "unknown" or not receipt.startswith(side.PREFIX)
                or type(ctx.get("truncated")) is not bool or ctx.get("is_group") is False):
            return None
        at, end = ctx.get("source_start_ms"), ctx.get("source_end_ms")
        if (type(at) is not int or type(end) is not int or not now - LOOKBACK <= at <= row["t_start"]
                or not at < end <= at + 26 * 3_600_000):
            return None
        truncated |= ctx["truncated"]
        actor, body = source.split(text)
        if actor:
            text = body
    elif ctx.get("is_group") is not True:
        return None
    elif channel == "screen":
        if (not re.fullmatch(re.escape(f"wechat:{sid}:ocr:") + r"[0-9a-f]{20}", receipt)
                or ctx.get("bubble_side") not in ("self", "peer")
                or (ctx["bubble_side"] == "self") != (actor == "self")):
            return None
        own = actor == "self"
        # A nickname carried over by scroll tracking is not an independent
        # observation. Keep the message visible without seeding a new link.
        if not own:
            how = ctx.get("sender_evidence")
            if ctx.get("title_evidence") or how not in (None, "unknown", "later_label"):
                actor = ""
            else:
                if how == "unknown":
                    actor = ""
                avatar = _avatar(ledger, receipt, at)
    elif channel == "notification" and not re.fullmatch(re.escape(f"wechat:{sid}:notif:") + r"[0-9a-f]{20}", receipt) or channel == "catchup" and not receipt.startswith(plan.PREFIX):
        return None
    elif channel == "archive":
        own = actor == "self"

    windows = settings["windows"]
    if any(a <= row["t_start"] < b or (at < b and (end or at + 1) > a) for a, b in windows):
        return None
    actor = " ".join(actor.split())
    marker = guard.actor_key(actor)
    self_alias = bool(marker) and marker in settings["self_names"]
    if not own and (self_alias or source.incoming_actor(actor) == "peer"
                    or marker in {"unknown", "管理员", "群主"}):
        actor = ""
    signal = Signal(row["id"], room, channel, at, text, actor, "" if self_alias else avatar, end, truncated)
    return Entry(signal, title, own, row["body_text"] if channel == "sidebar" else "", no_guess=self_alias)


_QUERY = """
    SELECT id, source, kind, source_id, connector, device_id, actor, t_start, deleted,
           valid_until, privacy_tier, revision, updated_at,
           CASE WHEN length(CAST(body_text AS BLOB)) <= 16384 THEN body_text END AS body_text,
           CASE WHEN length(CAST(event_json AS BLOB)) <= 65536 THEN event_json END AS event_json
      FROM raw_events
     WHERE source='wechat' AND t_start BETWEEN ? AND ?
       AND kind IN ('message', 'message_recall', 'visible_message', 'notification_message', 'sidebar_preview')
     ORDER BY t_start DESC, id
     LIMIT ?
"""


def _unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("Ambiguous receipt")
    return obj


def _snapshot(db, now):
    results, size = [], 0
    for row in db.execute(_QUERY, (now - LOOKBACK, now, MAX_ROWS + 1)):
        size += len((row["event_json"] or "").encode())
        if size > MAX_BYTES or len(results) == MAX_ROWS:
            return results, True
        results.append(row)
    return results, False


def _rules(db):
    return [dict(r) for r in db.execute("SELECT * FROM privacy_rules ORDER BY priority, id")]


def _view(db, root, rows, limited, settings, rules, now):
    excluded = _excluded(settings)
    local, exported = restore._device(), default_device_id()
    log = RawLog(root / "raw", create=False)
    deleted = log.deleted_ids()
    # Avoid privacy_overrides() here, as it backs up a corrupt ledger on disk.
    overrides = log._read_privacy_overrides() if log.privacy_overrides_path.exists() else {}
    ledger = _links(root, now)
    accepted, approvals = [], {}
    settings = dict(settings, self_names={guard.actor_key(x) for x in settings["self_names"]})
    veto = guard.Vetoes(settings["self_names"])
    direct_ambient = set()

    def classify(event):
        ctx, provenance = event["context"], event["provenance"]
        name, sid = ctx["session_name"], ctx["session_id"]
        if (sid, name) not in approvals:
            approvals[sid, name] = _safe_title(sid, name, excluded)
        if not approvals[sid, name]:
            return None
        kind, connector, mode = event["kind"], provenance["connector"], ctx.get("capture_mode")
        channel = CHANNELS.get((kind, connector, mode))
        if kind == "message_recall" and connector == archive.CONNECTOR:
            # The standard archive reader can omit capture_mode on recalls.
            # Accept either local device spelling solely for this veto.
            if event["device_id"] not in (local, exported):
                return None
        elif event["device_id"] != (exported if channel == "archive" else local):
            return None
        # Neither aliases nor a common display name establish identity.
        room = source.digest([local, sid, name])
        if ctx.get("is_group") is False:
            veto.direct.add(room)
            if sid == source.sid(name):
                direct_ambient.add((sid, source.display(name)))
            return None
        if guard.recalled(kind, ctx, event["content"].get("text")):
            veto.recall(room, event["t_start"])
            return None
        return (room, channel) if channel else None

    def deny(event, room, channel):
        ctx, at = event["context"], event["t_start"]
        receipt = event["provenance"]["source_id"]
        avatar = _avatar(ledger, receipt, at) if channel == "screen" else ""
        veto.block(room, at, ctx, channel, event.get("actor"), event["content"].get("text"), avatar)

    # Soft deletion clears the SQLite content and a cold rebuild also removes
    # the row. Only the explicit negative keys are ever read from the log.
    withheld = {r["id"] for r in rows if r["deleted"]}
    withheld.update(key for key, value in overrides.items()
                    if value["tier"] == "redacted" or value.get("lock")
                    or (value["tier"] == "local_only" and value.get("lock") is not False))
    withheld.update(deleted)
    for event in guard.withdrawn(log, withheld if rows else (), now - LOOKBACK, now):
        if event.get("kind") not in REVIEW_KINDS:
            continue
        classification = classify(event)
        if classification:
            deny(event, *classification)

    for row in rows:
        try:
            event = json.loads(row["event_json"], object_pairs_hook=_unique)
            if not isinstance(event, dict) or not all(isinstance(event.get(k), dict)
                    for k in ("context", "provenance", "privacy", "content")):
                continue
            provenance = event["provenance"]
            if (any(event[k] != row[k] for k in ("id", "source", "kind", "actor", "device_id", "t_start"))
                    or any(provenance[k] != row[k] for k in ("connector", "source_id"))
                    or not isinstance(row["source_id"], str) or not row["source_id"]
                    or type(event["t_start"]) is not int):
                continue
            classification = classify(event)
            if not classification:
                continue
            room, channel = classification
            # Disabling a channel removes its positive evidence but never
            # cancels a deletion, a lock, a recall or a direct-chat veto.
            if (row["id"] in withheld or row["valid_until"] is not None or event.get("valid_until") is not None
                    or replay_guards.deleted(db, event) or not _safe_privacy(row, event, rules, overrides)):
                deny(event, room, channel)
                continue
            if channel not in settings["channels"]:
                continue
            ctx = event["context"]
            identity = (ctx["session_id"], ctx["session_name"])
            if settings["watch_only"] is not None and identity not in settings["watch_only"]:
                continue
            if channel == "notification" and settings["notify_only"] is not None and identity not in settings["notify_only"]:
                continue
            item = _plain(row, event, channel, settings, room, ledger, now)
            if item is not None:
                accepted.append(item)
                if channel != "sidebar":
                    veto.observe_message(room, item.signal.at, item.signal.text)
        except (ValueError, KeyError, TypeError, OverflowError, RecursionError, AttributeError):
            # A malformed record supplies no actor, no location, and no corroboration.
            continue
    # Older versions stored the cleaned name on DMs. Its ambient ID and
    # spelling can veto a room, never supply a match or bridge another ID.
    if direct_ambient:
        for sid, name in approvals:
            if (sid, source.display(name)) in direct_ambient:
                veto.direct.add(source.digest([local, sid, name]))
    veto.prepare()
    # A preview cannot establish group status by itself, including when
    # every corroborating group message has since been withdrawn.
    active = []
    groups = set()
    for x in accepted:
        s = x.signal
        if veto.withheld(s):
            if s.avatar:
                veto.avatars.add((s.room, s.avatar))
            continue
        if s.channel == "sidebar":
            if veto.whole_message(s, x.original):
                continue
        else:
            groups.add(s.room)
        active.append(x)
    visible = []
    for x in active:
        s = x.signal
        if s.room not in groups:
            continue
        if s.channel == "screen":
            # A withdrawn avatar must never anchor a name. Keep independent
            # text evidence for other messages even if the avatar was reused.
            disputed = veto.text_conflict(s)
            if disputed or (s.room, s.avatar) in veto.avatars:
                x = replace(x, signal=replace(s, avatar=""), no_guess=x.no_guess or disputed)
        visible.append(x)
    return Window(tuple(visible), limited, ledger[0])


def _settings(root):
    settings = source.policy(root, require_recall=True)
    now = now_ms()
    if any(start <= now < end for start, end in settings["windows"]):
        raise ValueError("Group review paused")
    path = root / "builtin_modules_config.json"
    if os.path.lexists(path):
        modules = source.strict_json(path).get("modules")
        if not isinstance(modules, dict):
            raise ValueError("Invalid module policy")
        chat = modules.get("chat", {})
        if (not isinstance(chat, dict) or chat.get("enabled", True) is not True
                or chat.get("privacy_tier", "local_only") not in ("local_only", "shareable")):
            raise ValueError("Group review disabled")
    return settings


def checked_read(root: Path, project):
    """Resolve and render inside the authorization boundary. Nothing is cached."""
    restore._check_database(root)
    stamp = _stamp(root)
    settings = _settings(root)
    now = now_ms()
    db_path = root / "hub.sqlite3"
    guard = source.guard_sqlite(db_path)
    with _read_index(root) as db:
        version = db.execute("PRAGMA data_version").fetchone()[0]
        db.execute("BEGIN")
        rows, limited = _snapshot(db, now)
        rules = _rules(db)
        result = project(_view(db, root, rows, limited, settings, rules, now))
        db.rollback()
        # Other collectors may have run while this owner was searching.
        # Only a change in this view or its privacy policy invalidates it.
        if (db.execute("PRAGMA data_version").fetchone()[0] != version
                and ((rows, limited) != _snapshot(db, now) or rules != _rules(db))):
            raise ValueError("Group window changed")
    if (guard != source.guard_sqlite(db_path) or stamp != _stamp(root)
            or settings != _settings(root)):
        raise ValueError("Group consent changed")
    return result
