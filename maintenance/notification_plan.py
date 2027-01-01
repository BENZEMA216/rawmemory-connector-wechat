"""Match the local notification window to active, withdrawn and already-archived receipts."""

from __future__ import annotations

import datetime as dt
import re
import sqlite3
from collections import defaultdict
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path

import notification_source as source
from context_hub import replay_guards
from context_hub.raw_log import RawLog

HOUR = 3_600_000
DAY = 24 * HOUR
CONNECTOR = "wechat-notification"
MODE = "macos_notification_center_local_recovery"
PREFIX = "wechat:notification-history:"


def native_id(notice):
    return PREFIX + notice.native


def fingerprint(s, length=20):
    return sha256(s.encode()).hexdigest()[:length]


def day(at):
    return dt.datetime.fromtimestamp(at / 1000, dt.UTC).strftime("%Y%m%d")


def path_to_session(sid, aliases):
    path = []
    while sid:
        if sid in path or len(path) >= 32:
            return ()
        path.append(sid)
        if sid not in aliases or aliases[sid] == sid:
            return tuple(path)
        sid = aliases[sid]
    return ()


def canonical(sid, aliases):
    route = path_to_session(sid, aliases)
    return route[-1] if route else sid


def historical_targets(keys, legacy):
    """Traverse old identifiers only as evidence against capture or duplication."""
    targets = set()
    for key in keys:
        if key in legacy:
            targets.update(path_to_session(key, legacy))
    return targets


def binding(notice, policy):
    n = source.display(notice.title)
    aliases = policy["bindings"]
    original = source.sid(n)
    keys = {original, source.key(n), source.compact_mixed(n), n}
    legacy = policy.get("legacy_bindings", {})
    old_routes = [path_to_session(k, legacy) for k in keys if k in legacy]
    routes = [path_to_session(k, aliases) for k in keys if k in aliases]
    if old_routes and (not all(old_routes) or not all(routes)
                       or len({p[-1] for p in old_routes + routes}) > 1):
        return None
    routes = routes or [(original,)]
    if not all(routes) or len({p[-1] for p in routes}) != 1:
        return None
    session = routes[0][-1]
    if not re.fullmatch(r"[\w:@.-]{1,180}", session):
        return None
    name = policy["names"].get(session) or n
    keys.update(x for route in routes for x in route)
    legacy_name = " ".join(n.translate(source.STRIP_DOT_CONFUSABLES).split())
    legacy_alias_keys = {
        k
        for k in (
            source.legacy_sid(notice.title),
            source.legacy_sid(name),
            source.restriction_key(notice.title),
            source.compact_mixed(legacy_name),
            legacy_name,
        )
        if k
    }
    restriction_targets = set(keys) | {notice.title, name} | legacy_alias_keys
    for legacy_k in legacy_alias_keys:
        if legacy_k in aliases:
            restriction_targets.update(path_to_session(legacy_k, aliases))
    restriction_targets.update(historical_targets(restriction_targets, legacy))
    legacy_names = policy.get("legacy_names", {})
    restriction_targets.update({legacy_names[k] for k in restriction_targets if k in legacy_names})
    if any(rk in policy["excluded"] for x in restriction_targets for rk in source.restriction_keys(x)):
        return None
    if name != n and source.blocked(source.Notice("", 0, name, notice.body), notice.body):
        return None
    return session, name


@dataclass(repr=False)
class Existing:
    at: int
    text: str
    deleted: bool
    recall: bool
    self_sent: bool
    actor: str
    banner: str | None
    visible_recall_at: int | None

    def may_have_recalled(self, at):
        # A subsequent notification cannot be the message withdrawn by a
        # system line that was already on screen. Keep a full minute for
        # delayed delivery and clock skew. Unknown and edited evidence vetoes.
        return self.recall and (
            self.deleted or self.visible_recall_at is None or at <= self.visible_recall_at + 60_000
        )


def room_index(db):
    """One global ambiguity check per frame, even when it contains many dates."""
    return tuple(db.execute("""
        SELECT DISTINCT json_extract(event_json,'$.context.session_id'),
                        json_extract(event_json,'$.context.session_name'),
                        json_extract(event_json,'$.context.is_group')
          FROM raw_events WHERE source='wechat' AND deleted=0
           AND kind IN ('message','notification_message','visible_message')
           AND json_valid(event_json)
    """))


class History:
    def __init__(self, root: Path, db: sqlite3.Connection, notices, policy, *, window_notices=None, rooms=None):
        self.aliases = policy["bindings"]
        self.identities = defaultdict(set)
        self.items = defaultdict(list)
        self.folded_items = defaultdict(list)
        self.native = set()
        self.current = set()
        self.removed = set()
        self.legacy = policy.get("legacy_bindings", {})
        self.recalled = {}
        self.recalled_folded = {}
        self.groups = set()
        self.deliveries = defaultdict(list)
        for notice in notices:
            if not notice.skip and not any(a <= notice.time < b for a, b in policy["windows"]):
                self.deliveries[(notice.title, notice.body)].append(notice)
            if source.RECALL.search(notice.body):
                resolved = binding(notice, policy)
                if resolved:
                    self.recalled[resolved[0]] = max(notice.time, self.recalled.get(resolved[0], 0))
                fk = source.restriction_key(notice.title)
                if fk:
                    self.recalled_folded[fk] = max(notice.time, self.recalled_folded.get(fk, 0))
        target = notices if window_notices is None else window_notices
        if not target:
            return
        pad = HOUR if window_notices is None else 2 * HOUR
        start = min(x.time for x in target) - pad
        end = max(x.time for x in target) + pad
        for s, name, grouped in room_index(db) if rooms is None else rooms:
            if isinstance(s, str) and s and isinstance(name, str) and name:
                session = canonical(s, self.aliases)
                self.identities[source.key(name)].add(session)
                if grouped == 1:
                    self.groups.add(session)
        log = RawLog(root / "raw", create=False)
        if log.tombstones_path.exists():
            source.local_file(log.tombstones_path)
        deleted = log.deleted_ids()
        for r in db.execute(
            """
            SELECT id, t_start, t_observed, source_id, kind, deleted, privacy_tier, body_text, actor, valid_until,
                   json_extract(event_json,'$.context.capture_mode') AS mode,
                   json_extract(event_json,'$.context.evidence_type') AS evidence,
                   json_extract(event_json,'$.context.session_id') AS session,
                   json_extract(event_json,'$.context.session_name') AS name,
                   json_extract(event_json,'$.context.recalled') AS recalled,
                   json_extract(event_json,'$.context.bubble_side') AS side,
                   json_extract(event_json,'$.context.is_group') AS grouped,
                   json_extract(event_json,'$.context.message_state') AS state
              FROM raw_events WHERE source='wechat' AND t_start BETWEEN ? AND ?
                AND kind IN ('message','notification_message','visible_message','message_recall')
        """,
            (start, end),
        ):
            self.native.add(r["source_id"])
            removed = (
                r["deleted"]
                or r["id"] in deleted
                or r["valid_until"] is not None
                or r["privacy_tier"] == "redacted"
            )
            (self.removed if removed else self.current).add(r["source_id"])
            self.add(
                r["t_start"],
                r["session"],
                r["name"],
                r["body_text"],
                r["actor"],
                removed,
                r["kind"] == "message_recall" or r["recalled"] or r["state"] == "recalled",
                r["side"] == "self",
                r["grouped"],
                r["source_id"] if r["kind"] == "notification_message" else None,
                r["kind"], r["mode"], r["evidence"], r["t_observed"],
            )
        # After a cold rebuild a withdrawn row can be absent from the active index.
        # Match only the relevant days in the immutable WeChat stream.
        for bucket in range(start // DAY, end // DAY + 1):
            folder = dt.datetime.fromtimestamp(bucket * 86400, dt.UTC).strftime("%Y/%m/%d")
            path = log.root / folder / "wechat.jsonl"
            if not path.exists() and not path.is_symlink():
                continue
            source.local_file(path)
            for entry in log._records(path):
                if entry.get("source") != "wechat" or entry.get("kind") not in {
                    "message",
                    "notification_message",
                    "visible_message",
                    "message_recall",
                }:
                    continue
                t = entry["t_start"]
                if not start <= t <= end:
                    continue
                ctx = entry.get("context") or {}
                self.native.add(entry["provenance"]["source_id"])
                l0_removed = entry["id"] in deleted or (entry.get("privacy") or {}).get("tier") == "redacted"
                if l0_removed:
                    self.removed.add(entry["provenance"]["source_id"])
                self.add(
                    t,
                    ctx.get("session_id"),
                    ctx.get("session_name"),
                    entry.get("content", {}).get("text"),
                    entry.get("actor"),
                    l0_removed,
                    entry["kind"] == "message_recall" or ctx.get("recalled") or ctx.get("message_state") == "recalled",
                    ctx.get("bubble_side") == "self",
                    ctx.get("is_group"),
                    entry["provenance"]["source_id"] if entry["kind"] == "notification_message" else None,
                    entry["kind"], ctx.get("capture_mode"), ctx.get("evidence_type"), entry.get("t_observed"),
                )

    def add(self, at, sid, name, text, actor, deleted, recall, self_sent, group, banner,
            kind, mode, evidence, observed):
        session = canonical(sid, self.aliases)
        if group and session:
            self.groups.add(session)
        item = Existing(
            at,
            source.normalized(text or ""),
            bool(deleted),
            bool(recall),
            self_sent or actor == "self",
            actor or "",
            banner,
            max(at, observed) if (
                recall and (kind, mode, evidence) in {
                    ("visible_message", "apple_vision_ocr_native_app", "visible_screen"),
                    ("notification_message", "macos_notification_ax_native_app", "os_notification"),
                } and source.RECALL.search(text or "")
                and type(observed) is int and 0 < observed and abs(at - observed) < 60_000
            ) else None,
        )
        if session:
            self.items[session].append(item)
        if name:
            self.items[source.key(name)].append(item)
            fk = source.restriction_key(name)
            if fk:
                self.folded_items[fk].append(item)

    def separate_delivery(self, notice, item):
        # A live 10-minute fingerprint may cover two identical OS deliveries.
        # Use a different one only if the earlier receipt is accounted for exactly.
        if item.banner not in self.current or item.banner in self.removed:
            return False
        near = [
            other for other in self.deliveries[notice.title, notice.body] if abs(other.time - item.at) <= 3000
        ]
        return (
            len(near) == 1
            and near[0].native != notice.native
            and abs(notice.time - near[0].time) > 6000
            and native_id(near[0]) not in self.removed
        )

    def classify(self, db, notice, policy):
        if notice.skip:
            return notice.skip, None
        sender, text = source.split(notice.body)
        reason = source.blocked(notice, text)
        if reason:
            return reason, None
        target = binding(notice, policy)
        if target is None or any(a <= notice.time < b for a, b in policy["windows"]):
            return "excluded", None
        sid, name = target
        label = source.key(notice.title)
        folded = source.restriction_key(notice.title)
        if self.identities.get(label) and self.identities[label] != {sid}:
            return "ambiguous", None
        last_recall = max(self.recalled.get(sid, 0), self.recalled_folded.get(folded, 0))
        if (last_recall and notice.time <= last_recall + 60_000) or source.RECALL.search(notice.body):
            return "withdrawn", None
        if native_id(notice) in self.removed or replay_guards.deleted_native(
            db, "wechat", CONNECTOR, native_id(notice)
        ):
            return "withdrawn", None
        if native_id(notice) in self.native:
            return ("recorded" if native_id(notice) in self.current else "archive_only"), None
        # Never remove a colon prefix from an unconfirmed, potentially direct message.
        display, has_count = source.chat_title(notice.title)
        group = sid in self.groups or has_count
        actor = source.incoming_actor((sender or "peer") if group else display)
        body = text if group else source.PREFIXES.sub("", notice.body).strip()
        tokens = {source.normalized(t) for t in (text, notice.body, body)}
        matches = []
        recall_risk = False
        accounted = set()
        exact_entries = self.items.get(sid, []) + self.items.get(label, [])
        # A known outgoing message belongs to the owner, not to the notification's sender.
        outgoing_deletes = {x.at for x in exact_entries if x.deleted and x.self_sent}
        legacy_display = " ".join(display.translate(source.STRIP_DOT_CONFUSABLES).split())
        legacy_sids = {s for s in (source.legacy_sid(notice.title), source.legacy_sid(name)) if s}
        sessions = {sid, source.sid(notice.title)} | legacy_sids
        sessions.update(historical_targets(sessions | {label, display, folded}, self.legacy))
        sessions.update(k for k in self.aliases if canonical(k, self.aliases) == sid)
        legacy_alias_keys = legacy_sids | {
            k for k in (folded, source.compact_mixed(legacy_display), legacy_display) if k
        }
        for legacy in legacy_alias_keys:
            if legacy in self.aliases:
                legacy_target = canonical(legacy, self.aliases)
                if legacy_target:
                    sessions.add(legacy_target)
                    sessions.update(k for k in self.aliases if canonical(k, self.aliases) == legacy_target)
        seen = set()
        entries = []
        for bucket_items in (
            [self.items.get(s, []) for s in sessions]
            + [self.items.get(label, []), self.folded_items.get(folded, []) if folded else []]
        ):
            for item in bucket_items:
                if id(item) not in seen:
                    seen.add(id(item))
                    entries.append(item)
        for session in sessions:
            if any(
                abs(t - notice.time) <= 3000 and t not in outgoing_deletes
                for t, _ in replay_guards.gaps(db, session)
            ):
                return "withdrawn", None
        for item in entries:
            delta = abs(item.at - notice.time)
            if delta > HOUR or (item.self_sent and not item.recall):
                continue
            if item.deleted and delta <= 3000:
                return "withdrawn", None
            if item.recall:
                recall_risk |= item.may_have_recalled(notice.time) or item.text in tokens
                continue
            if (
                group
                and sender
                and not item.deleted
                and item.actor not in {"", "peer", "unknown", name}
                and source.restriction_key(item.actor) != source.restriction_key(name)
                and source.restriction_key(item.actor) != source.restriction_key(sender)
            ):
                continue
            if item.text in tokens or any(
                t.endswith(("…", "..."))
                and len(t.rstrip("….")) >= 12
                and item.text.startswith(t.rstrip("…."))
                for t in tokens
            ):
                if item.deleted:
                    return "withdrawn", None
                if (
                    delta > 3000
                    and item.text in tokens
                    and item.banner
                    and self.separate_delivery(notice, item)
                ):
                    accounted.add(item.banner)
                    continue
                matches.append(delta)
        if matches:
            return ("recorded" if min(matches) <= 3000 else "possible_duplicate"), None
        if recall_risk:
            return "withdrawn", None
        # Cover a deleted live banner even when the old body is no longer indexed.
        legacy_authors = {
            " ".join(a.translate(source.STRIP_DOT_CONFUSABLES).split())
            for a in (source.display(notice.title), name)
        }
        authors = {sender or actor, actor, source.display(notice.title), name, "peer"} | {
            a for a in legacy_authors if a
        }
        for s in sessions:
            for bucket in range((notice.time - 3000) // 600000, (notice.time + 3000) // 600000 + 1):
                for author in authors:
                    for content in tokens:
                        token = fingerprint(f"wx_notif|{s}|{bucket}|{author}|{content}")
                        key = f"wechat:{s}:notif:{token}"
                        if (key in self.native and key not in accounted) or replay_guards.deleted_native(
                            db, "wechat", CONNECTOR, key
                        ):
                            return "prior_banner", None
        return "eligible", event(notice, sid, name, actor, group, body)


def event(row, sid, name, actor, group, text):
    stamp = day(row.time)
    return {
        "source": "wechat",
        "kind": "notification_message",
        "actor": actor,
        "t_start": row.time,
        "t_end": row.time,
        "episode_id": "ep_chat_" + fingerprint(f"wechat:{sid}:{stamp}", 14),
        "content": {"title": name + " · " + actor, "text": text},
        "context": {
            "session_id": sid,
            "session_name": name,
            "thread_id": f"wx_thr_{sid}_{stamp}",
            "platform": "wechat",
            "capture_mode": MODE,
            "is_group": group,
            "recalled": False,
            "message_state": "active",
            "evidence_type": "os_notification",
            "time_basis": "system_delivery",
        },
        "provenance": {"connector": CONNECTOR, "source_id": native_id(row)},
        "privacy": {
            "tier": "local_only",
            "device_bound": True,
            "locked": True,
            "pii_tags": ["unlisted_im_chat"],
        },
    }


def compare(root, db, settings, notices, counts, *, eligible_notices=None):
    target = notices if eligible_notices is None else eligible_notices
    history = History(root, db, notices, settings, window_notices=eligible_notices)
    summary = counts.copy()
    events = []
    for row in target:
        reason, candidate = history.classify(db, row, settings)
        summary[reason] += 1
        if candidate:
            events.append(candidate)
    summary.setdefault("eligible", 0)
    return dict(summary), events
