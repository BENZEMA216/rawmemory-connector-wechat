"""Visible unselected rows, never a transcript. Only stdin is used for OCR.
The two clocks are deliberately separate. A coarse label can veto a paused
source. It must never masquerade as the actual send time of a message.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hmac
import json
import os
import re
import secrets
import sqlite3
import sys
import unicodedata
from collections import Counter
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

from context_collectors.capture_audit import _read_index
from context_hub import replay_guards
from context_hub.models import now_ms
from context_hub.store import HubStore

sys.path.insert(0, str(Path(__file__).resolve().parent))
import notification_plan as plan
import notification_source as source
import restore_notifications as restore

KIND = "sidebar_preview"
CONNECTOR = "wechat-sidebar"
PREFIX = "wechat:sidebar:"
MODE = "foreground_sidebar_local"
MAX_ROWS = 40
# Mirror SidebarRecognition.hasSummaryTruncationText, including the shapes
# Vision substitutes for three dots. Never fold a single interior middle dot.
ELLIPSIS = re.compile(r"(?:\.{2,}|[…⋯]+|·{3,}|•{3,}|(?:\.[ \t]+){2}\.)\s*$")
RESTRICTED = re.compile(
    r"(?:\[|【)\s*(?:草稿|draft|图片|语音|视频|红包|位置|链接|动画表情|表情|文件|聊天记录|名片|小程序|转账|"
    r"sticker|file|link|video|voice|photo|image|emoji)\s*(?:\]|】)|https?://|www\.|"
    r"(?:验证码|动态码|校验码|口令|密码|安全码|verification\s*code|secret|passcode|otp|password)", re.IGNORECASE
)
CODE_IN_BODY = re.compile(r"(?<!\d)(?:\d[ -]?){4,8}(?!\d)")
SYSTEM = {"服务号", "文件传输助手", "订阅号", "折叠置顶聊天", "official accounts", "subscriptions", "file transfer"}


def _settings(root):
    return source.policy(root, require_sidebar=True)


_WEEK = ("monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday")
_WEEKDAYS = {key: i for i, day in enumerate(_WEEK)
             for key in (day, day[:3], "周" + "一二三四五六日"[i], "星期" + "一二三四五六日"[i])}
_WEEKDAYS.update({"星期天": 6, "周天": 6})
_MONTHS = {key: i for i, name in enumerate(
    ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"], 1
) for key in (name, name[:3])}


def _calendar_day(label, today):
    if label in _WEEKDAYS:
        delta = (today.weekday() - _WEEKDAYS[label]) % 7
        if delta == 0:
            raise ValueError("Ambiguous weekday")
        return today - dt.timedelta(days=delta)
    cjk = re.fullmatch(r"(?:(\d{4})年)?(\d{1,2})月(\d{1,2})[日号]", label)
    numeric = re.fullmatch(r"(?:(\d{2}|\d{4})[/.-])?(\d{1,2})[/.-](\d{1,2})", label)
    english = re.fullmatch(r"([a-z]+)\.?\s+(\d{1,2})(?:,?\s+(\d{2}|\d{4}))?", label)
    if cjk or numeric:
        year, month, day = (cjk or numeric).groups()
    elif english and english[1] in _MONTHS:
        month, day, year = _MONTHS[english[1]], english[2], english[3]
    else:
        return None
    month, day = int(month), int(day)
    if year:
        y = int(year) + (2000 if len(year) == 2 else 0)
    else:
        y = today.year - int((month, day) > (today.month, today.day))
    return dt.date(y, month, day)


def interval(label: str, observed: int) -> tuple[int, int]:
    """One interval in the local calendar. Never substitute the observation date on error."""
    now = dt.datetime.fromtimestamp(observed / 1000)
    label = unicodedata.normalize("NFKC", label.strip()).lower()
    label = re.sub(r"\s*([:/-])\s*", r"\1", label)
    label = re.sub(r"\s+", " ", label)
    if label in {"刚刚", "just now"}:
        return observed - 90_000, observed + 1
    date, minute = _calendar_day(label, now.date()), None
    if date is None:
        match = re.fullmatch(
            r"(?:(昨天|昨日|前天|yesterday|today|今天|\d{4}[/.-]\d{1,2}[/.-]\d{1,2})\s*)?"
            r"(?:(?:(凌晨|上午|早上|中午|下午|晚上)\s*)?(\d{1,2}):(\d{2})(?:\s*(am|pm))?)?", label
        )
        if not match or not label:
            raise ValueError("Unknown date")
        day, prefix, hour, mins, suffix = match.groups()
        date = now.date()
        if day in ("昨天", "昨日", "前天", "yesterday"):
            date -= dt.timedelta(days=2 if day == "前天" else 1)
        elif day and day not in ("今天", "today"):
            date = _calendar_day(day, date)
        if hour:
            h = int(hour)
            if prefix and suffix:
                raise ValueError("Ambiguous time")
            if prefix == "中午" and not (h == 12 or 1 <= h <= 2):
                raise ValueError("Ambiguous noon")
            if prefix or suffix:
                if not 1 <= h <= 12:
                    raise ValueError("Invalid time")
                pm = prefix in ("中午", "下午", "晚上") or suffix == "pm"
                h = h % 12 + (12 if pm else 0)
            minute = dt.time(h, int(mins))
    a = dt.datetime.combine(date, minute or dt.time())
    b = a + (dt.timedelta(minutes=1) if minute else dt.timedelta(days=1))
    if a > now or date.year < 2011:
        raise ValueError("Future or invalid time")
    return int(a.timestamp() * 1000), int(b.timestamp() * 1000)


@dataclass(frozen=True, repr=False)
class Preview:
    row: source.Notice
    end: int
    session: str
    name: str
    truncated: bool
    unread: int | None

    def event(self, now, device):
        context = {
            "session_id": self.session, "session_name": self.name, "platform": "wechat",
            "capture_mode": MODE, "evidence_type": KIND, "time_basis": "observation",
            "truncated": self.truncated, "source_start_ms": self.row.time, "source_end_ms": self.end,
        }
        if self.unread is not None:
            context["unread"] = self.unread
        return {
            "source": "wechat", "kind": KIND, "device_id": device,
            "actor": "unknown", "t_start": now, "t_end": now,
            "content": {"title": self.name + " · 列表摘要", "text": self.row.body}, "context": context,
            "provenance": {"connector": CONNECTOR, "source_id": self.row.native},
            "privacy": {"tier": "local_only", "locked": True, "device_bound": True,
                        "pii_tags": ["unlisted_im_chat"]},
        }


def _parse(data, observed, policy):
    if not isinstance(data, dict):
        return None
    fields = [data.get(k) for k in ("title", "summary", "timeLabel")]
    if any(not isinstance(x, str) or not x.strip() or len(x) > limit
           or any(unicodedata.category(c) in ("Cc", "Cs", "Cf") for c in x)
           for x, limit in zip(fields, (96, 320, 32))):
        return None
    title, text, label = [x.strip() for x in fields]
    truncated, unread = data.get("truncated"), data.get("unread")
    if type(truncated) is not bool or (unread is not None and (type(unread) is not int or not 0 <= unread <= 9999)):
        return None
    if (ELLIPSIS.search(title) or source.key(title) in {source.key(s) for s in SYSTEM}
            or "…" in title or "..." in title or "⋯" in title):
        return None
    clean = unicodedata.normalize("NFKC", title + "\n" + text)
    if (RESTRICTED.search(clean) or source.RECALL.search(clean)
            or CODE_IN_BODY.search(unicodedata.normalize("NFKC", text))
            or not any(c.isalnum() for c in source.split(text)[1])):
        return None
    try:
        at, end = interval(label, observed)
    except (ValueError, OverflowError, OSError):
        return None
    if any(at < b and end > a for a, b in policy["windows"]):
        return None
    # Stable as the unread badge, list position and day-relative label change.
    # This is a snapshot of the same summary, never a count of repeated sends.
    fingerprint = source.digest([source.key(title), dt.date.fromtimestamp(at / 1000).isoformat(),
                                 source.normalized(ELLIPSIS.sub("", text))])
    notice = source.Notice(PREFIX + fingerprint, at, title, text)
    if source.blocked(notice, source.split(text)[1]):
        return None
    target = plan.binding(notice, policy)
    if not target:
        return None
    return Preview(notice, end, *target, truncated or bool(ELLIPSIS.search(text)), unread)


@dataclass(frozen=True, repr=False)
class _Summary:
    whole: str
    prefix: str
    rest: str
    truncated: bool

    @classmethod
    def parse(cls, raw, truncated):
        prefix, rest = source.split(raw)
        return cls(source.normalized(ELLIPSIS.sub("", raw)), source.normalized(prefix),
                   source.normalized(ELLIPSIS.sub("", rest)), truncated or bool(ELLIPSIS.search(raw)))

    def matches(self, text, actor, self_sent, group, *, coverage=False, restricted=False):
        # A colon in a direct message can be part of the text. Dropping the
        # prefix is safe for matching only when its speaker is compatible.
        def same(term):
            if not term:
                return False
            if self.truncated:
                return (not coverage or len(term) >= 6) and text.startswith(term)
            return text == term

        if not self.prefix:
            return same(self.whole) or same(self.rest)
        if not group and same(self.whole):
            return True
        if restricted:
            return same(self.whole) or same(self.rest)
        if self_sent or actor == "self":
            return False
        if actor in ("peer", "unknown", "", None):
            # An unattributed group message does not prove a particular
            # speaker. Retain the preview separately instead of guessing.
            return same(self.whole)
        return self.prefix == source.normalized(actor) and (same(self.whole) or same(self.rest))


def _proved_absent(db, history, item):
    """A weak prefix may suppress an extra preview. It can never identify a sender."""
    sid, row = item.session, item.row
    key, folded = source.key(row.title), source.restriction_key(row.title)
    if history.identities.get(key, {sid}) != {sid} or sid in history.recalled or folded in history.recalled_folded:
        return False
    ids = {sid, source.sid(row.title), source.legacy_sid(row.title), source.legacy_sid(item.name)}
    ids.update(plan.historical_targets(ids | {key, folded, row.title}, history.legacy))
    ids.update(k for k in history.aliases if plan.canonical(k, history.aliases) == sid)
    ids.update(plan.canonical(k, history.aliases) for k in list(ids) + [folded])
    buckets = [history.items.get(i, ()) for i in ids | {key}] + [history.folded_items.get(folded, ())]
    start, end = row.time, item.end
    if any(replay_guards.crosses(replay_guards.gaps(db, s), start, None, end - 1, None) for s in ids):
        return False
    summary = _Summary.parse(row.body, item.truncated)
    grouped = sid in history.groups or sid.endswith("@chatroom")
    for group in buckets:
        for other in group:
            if start - plan.HOUR <= other.at < end + plan.HOUR:
                if other.may_have_recalled(start) or (other.deleted and start <= other.at < end):
                    return False
                if summary.matches(other.text, other.actor, other.self_sent, grouped,
                                   restricted=other.deleted or other.recall):
                    return False
    return True


def _receipt(root, *, create=False):
    base = root
    for component in ("plugin_state", source.PLUGIN, "sidebar"):
        base = base / component
        if create:
            base.mkdir(mode=0o700, exist_ok=True)
        if (base.resolve() != base.absolute() or not base.is_dir() or base.stat().st_uid != os.getuid()
                or base.stat().st_mode & (0o077 if component == "sidebar" else 0o022)):
            raise ValueError("Unsafe state directory")
    path = base / "owner.json"
    if create and not os.path.lexists(path):
        restore._save_receipt(path, secrets.token_hex(32))
    if source.local_file(path).st_mode & 0o077:
        raise ValueError("Unsafe receipt")
    data = source.strict_json(path)
    token = data.get("undo")
    if data.get("version") != 1 or not isinstance(token, str) or not re.fullmatch("[0-9a-f]{64}", token):
        raise ValueError("Invalid receipt")
    return token


def _present(db, item):
    return (replay_guards.deleted_native(db, "wechat", CONNECTOR, item.row.native)
            or db.execute("SELECT 1 FROM raw_events WHERE source='wechat' AND source_id=?",
                          (item.row.native,)).fetchone() is not None)


def accept(root, request):
    policy = _settings(root)
    database = restore._check_database(root)
    observed, rows = request.get("observed"), request.get("rows")
    if type(observed) is not int or not isinstance(rows, list) or len(rows) > MAX_ROWS:
        raise ValueError("Invalid sidebar frame")
    result = {"status": "ok", "created": 0, "skipped": len(rows)}
    if not 0 <= now_ms() - observed <= 30_000:
        raise ValueError("Expired observation")
    labels = Counter(source.key(x["title"]) for x in rows
                     if isinstance(x, dict) and isinstance(x.get("title"), str))
    parsed = [item for data in rows if (item := _parse(data, observed, policy))]
    sessions = Counter(x.session for x in parsed)
    with _read_index(root) as db:
        fresh = [x for x in parsed if labels[source.key(x.row.title)] == 1 and sessions[x.session] == 1
                 and not _present(db, x)]
    if not fresh:
        return result
    device = restore._device()
    # Keep the full-text check out of the writer transaction. Fail and retry on
    # any intervening commit. The immutable archive also vetoes withdrawn text.
    with closing(restore.SupplementStore(root, kind=KIND, connector=CONNECTOR, mode=MODE)) as store, closing(
        sqlite3.connect((root / "hub.sqlite3").as_uri() + "?mode=ro", uri=True, timeout=3)
    ) as db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA temp_store=MEMORY")
        version = db.execute("PRAGMA data_version").fetchone()[0]
        candidates = []
        rooms = plan.room_index(db)
        # Limit the archive to days actually represented on screen.
        for group in sorted({x.row.time // plan.DAY for x in fresh}):
            bucket = [x for x in fresh if x.row.time // plan.DAY == group]
            probes = [source.Notice("", t, x.row.title, x.row.body)
                      for x in bucket for t in (x.row.time, x.end - 1)]
            history = plan.History(root, db, probes, policy, rooms=rooms)
            candidates.extend(x for x in bucket if _proved_absent(db, history, x))
        if not candidates:
            return result
        token = _receipt(root, create=True)
        with store.batch_write():
            if db.execute("PRAGMA data_version").fetchone()[0] != version:
                raise ValueError("Concurrent delivery")
            for x in candidates:
                if database != restore._check_database(root) or policy != _settings(root) or not 0 <= now_ms() - observed <= 60_000:
                    raise ValueError("Controls changed")
                if _present(store._batch.conn, x):
                    continue
                event = x.event(observed, device)
                event["provenance"]["extra"] = {"sidebar_receipt": restore._tag(token, event)}
                saved = store.ingest_event(event)
                if saved["status"] != "created":
                    raise ValueError("Unconfirmed receipt")
                result["created"] += 1
                result["skipped"] -= 1
            if (len(store._batch.deferred_archives) != result["created"]
                    or database != restore._check_database(root)
                    or _settings(root) != policy or _receipt(root) != token):
                raise ValueError("Scope changed")
    return result


def _owned(db):
    return db.execute("""
        SELECT id,revision,project,privacy_tier,source_id,event_json,valid_until
          FROM raw_events WHERE source='wechat' AND connector=? AND kind=? AND deleted=0
            AND source_id LIKE 'wechat:sidebar:%'
    """, (CONNECTOR, KIND))


def undo(root, *, preview_only=True, selected_ids=None):
    """A separate owner action, limited to unmodified plugin receipts."""
    identity = restore._check_database(root)
    token = _receipt(root)
    with closing(HubStore(root, read_only=preview_only)) as store, store._tx(not preview_only) as db:
        overrides = store.raw_log.privacy_overrides()
        ids, preserved = [], 0
        for row in _owned(db):
            if selected_ids is not None and row["id"] not in selected_ids:
                continue
            item = json.loads(row["event_json"])
            proof = item["provenance"].get("extra", {}).get("sidebar_receipt")
            if not isinstance(proof, str) or not hmac.compare_digest(proof, restore._tag(token, item)):
                continue
            if (row["id"] != item["id"] or row["source_id"] != item["provenance"]["source_id"]
                    or row["valid_until"] is not None
                    or item["kind"] != KIND or item["context"].get("capture_mode") != MODE
                    or row["privacy_tier"] != "local_only" or not item["privacy"].get("locked")
                    or not item["privacy"].get("device_bound") or row["id"] in overrides
                    or not restore._unchanged(row, item, store.raw_log) or restore._cited(store, db, row["id"])):
                preserved += 1
            else:
                ids.append(row["id"])
        if identity != restore._check_database(root) or token != _receipt(root):
            raise ValueError("Database or receipt changed")
        if preview_only:
            return {"reversible": len(ids), "preserved": preserved}
        if ids:
            removed = store._soft_delete_raw_ids_in_tx(
                db, ids, now=now_ms(), record_tombstones=True, record_replay_guards=True
            )
            if removed["deleted"] != len(ids):
                raise ValueError("Incomplete withdrawal")
        return {"reverted": len(ids), "preserved": preserved}


def coverage(root):
    """Read-only evidence join. Never use a summary to rewrite a message or determine access."""
    restore._check_database(root)
    counts = Counter(previews=0, matched=0, ambiguous=0, preview_only=0)
    with _read_index(root) as db:
        db.execute("BEGIN")
        for row in _owned(db):
            item = json.loads(row["event_json"])
            if row["privacy_tier"] != "local_only" or row["valid_until"] is not None:
                continue
            counts["previews"] += 1
            ctx, body = item["context"], item["content"]["text"]
            at, end = ctx["source_start_ms"], ctx["source_end_ms"]
            summary = _Summary.parse(body, ctx["truncated"])
            # The list carries an approximate message date. Observation-time
            # foreground OCR can arrive later. Never match on title alone.
            hits = 0
            for idx, record in enumerate(db.execute("""
                SELECT actor,body_text,kind,t_start,
                       json_extract(event_json,'$.context.bubble_side') AS side,
                       json_extract(event_json,'$.context.is_group') AS grouped FROM raw_events
                WHERE source='wechat' AND kind IN ('message','notification_message','visible_message')
                 AND t_start>=? AND t_start<? AND deleted=0 AND valid_until IS NULL
                 AND privacy_tier!='redacted' AND json_valid(event_json)
                 AND json_extract(event_json,'$.context.session_id')=?
                 AND json_extract(event_json,'$.context.recalled') IS NOT 1
                 AND json_extract(event_json,'$.context.message_state') IS NOT 'recalled'
                 AND coalesce(json_extract(event_json,'$.context.truncated'),0)=0
                 AND coalesce(json_extract(event_json,'$.context.is_truncated'),0)=0
                 AND coalesce(json_extract(event_json,'$.content.truncated'),0)=0
                LIMIT 1001
            """, (at, max(end, item["t_start"] + plan.HOUR), ctx["session_id"]))):
                if idx == 1000:  # The unseen tail might contain a second match.
                    hits = 2
                    break
                if record["t_start"] >= end and record["kind"] != "visible_message":
                    continue
                if ELLIPSIS.search(record["body_text"] or ""):
                    continue
                text = source.normalized(record["body_text"] or "")
                grouped = bool(record["grouped"]) or ctx["session_id"].endswith("@chatroom")
                if summary.matches(text, record["actor"], record["side"] == "self", grouped, coverage=True):
                    hits += 1
                    if hits > 1:
                        break
            counts["matched" if hits == 1 else "ambiguous" if hits else "preview_only"] += 1
    return dict(counts)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    for choice in ("capture", "coverage", "undo", "preview-undo"):
        mode.add_argument("--" + choice, action="store_true")
    args = parser.parse_args()
    try:
        root = args.data_dir
        if args.capture:
            data = sys.stdin.buffer.read(16385)
            if len(data) > 16384:
                raise ValueError("Oversized input")
            result = accept(root, json.loads(data))
        elif args.coverage:
            result = coverage(root)
        else:
            result = undo(root, preview_only=args.preview_undo)
        print(json.dumps({"status": "ok", **result}))
    except Exception:  # noqa: BLE001 - do not reflect owner data at this process boundary
        # Never propagate a sqlite, decoder or filesystem error containing owner text.
        print(json.dumps({"status": "unavailable"}))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
