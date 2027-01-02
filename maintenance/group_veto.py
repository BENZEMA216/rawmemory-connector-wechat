"""Negative-only rules for a disposable group review.

Nothing in the raw stream can add messages, speakers or rooms. A tombstone
outlives its index row. Use the old receipt only to withhold sibling copies.
"""
from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import unicodedata
from bisect import bisect_left
from collections import defaultdict

import notification_source as source
from sender_evidence import (
    ARCHIVE_LAG_MS,
    CONFLICT_WINDOW_MS,
    NOTIFICATION_LAG_MS,
    SCREEN_WINDOW_MS,
    _is_recalled,
    _is_substantial_text,
    _normalize_text,
)

DAY = 86_400_000
MAX_LOG_BYTES = 128 * 1024 * 1024
MAX_LINE = 2 * 1024 * 1024
MAX_VETOES = 65536


def printable(value):
    return all(c.isprintable() or c == "\u200d" or unicodedata.category(c) == "Zs" for c in value)


def actor_key(actor):
    # Only for vetoes. Do not coalesce distinct observed names for a grant.
    plain = unicodedata.normalize("NFKC", actor)
    plain = "".join(c for c in plain if unicodedata.category(c) != "Cf")
    return " ".join(plain.split()).casefold()


def recalled(kind, ctx, text):
    return (kind == "message_recall" or ctx.get("recalled") is True
            or ctx.get("message_state") == "recalled" or bool(ctx.get("recall_actor"))
            or isinstance(text, str) and (source.RECALL.search(text) or _is_recalled(text)))


def _name(actor):
    name = actor_key(actor) if isinstance(actor, str) else ""
    return "" if name in {"unknown", "peer", "管理员", "群主"} else name


def substantial(text):
    return _is_substantial_text(_normalize_text(text))


def _text_key(text):
    return hashlib.sha256(_normalize_text(text).encode()).digest()


class Intervals:
    """Sorted half-open intervals with a running high-water mark for overlaps."""

    def __init__(self):
        self.starts = defaultdict(list)

    def add(self, key, start, end):
        self.starts[key].append((start, end))

    def prepare(self):
        for windows in self.starts.values():
            windows.sort()
            end = 0
            for index, (a, b) in enumerate(windows):
                end = max(end, b)
                windows[index] = (a, end)

    def matches(self, key, at, end=0):
        windows = self.starts.get(key, ())
        i = bisect_left(windows, (end or at + 1,))
        return bool(i and windows[i - 1][1] > at)


class Vetoes:
    def __init__(self, self_names):
        self.self_names = self_names
        self.direct = set()
        self.avatars = set()
        self.copies = Intervals()
        self.conflicts = Intervals()
        self.recalls = Intervals()
        self.unsplit = Intervals()

    def recall(self, room, at):
        self.recalls.add(room, at - 120_000, at + 60_001)

    def block(self, room, at, ctx, channel, actor, text, avatar):
        if avatar:
            self.avatars.add((room, avatar))
        if not text or not isinstance(text, str):
            return
        first, last = at - 120_000, at + 60_001
        if channel == "sidebar":
            actor, body = source.split(text)
            start, stop = ctx.get("source_start_ms"), ctx.get("source_end_ms")
            if type(start) is int and type(stop) is int and 0 < stop - start <= 26 * 3_600_000:
                first, last = start, stop
            # A colon may have been part of the user's sent message.
            self._withhold(room, text, "", first, last)
            text = body
        elif substantial(text):
            # A notification can arrive before a bubble first becomes visible.
            # Conversely, withdrawing a screen bubble also covers older copies.
            earlier = max(SCREEN_WINDOW_MS, ARCHIVE_LAG_MS)
            later = {"notification": NOTIFICATION_LAG_MS, "catchup": NOTIFICATION_LAG_MS,
                     "screen": SCREEN_WINDOW_MS}.get(channel, ARCHIVE_LAG_MS)
            first, last = at - earlier, at + later + 1
        self._withhold(room, text, actor, first, last)

    def _withhold(self, room, text, actor, first, last):
        key = (room, _text_key(text))
        name = _name(actor)
        self.copies.add((key, name), first, last)
        self.copies.add((key, None), first, last)
        if name and name in self.self_names:
            # A local export can name the owner where the screen says self.
            # Use that equivalence for withdrawals only.
            self.copies.add((key, "self"), first, last)
        self.conflicts.add(key, first - CONFLICT_WINDOW_MS, last + CONFLICT_WINDOW_MS)

    def observe_message(self, room, at, text):
        # A visible message of the form "Name: text" can itself be the
        # entire content of the sidebar, especially for an outgoing message.
        self.unsplit.add((room, _text_key(text)), at, at + 1)

    def prepare(self):
        for index in (self.copies, self.conflicts, self.recalls, self.unsplit):
            index.prepare()

    def withheld(self, signal):
        s = signal
        if s.room in self.direct or self.recalls.matches(s.room, s.at, s.end):
            return True
        key = (s.room, _text_key(s.text))
        names = (_name(s.actor), "") if s.actor else (None,)
        return any(self.copies.matches((key, name), s.at, s.end) for name in names)

    def text_conflict(self, s):
        return self.conflicts.matches((s.room, _text_key(s.text)), s.at, s.end)

    def whole_message(self, s, original):
        key = (s.room, _text_key(original))
        return self.unsplit.matches(key, s.at, s.end) or self.copies.matches((key, None), s.at, s.end)


def withdrawn(log, ids, start, now):
    """Yield only removed receipts from the bounded local WeChat day buckets."""
    if not ids:
        return
    remaining, count = MAX_LOG_BYTES, 0
    for day in range(start // DAY, now // DAY + 1):
        folder = dt.datetime.fromtimestamp(day * 86400, dt.UTC).strftime("%Y/%m/%d")
        path = log.root / folder / "wechat.jsonl"
        if not os.path.lexists(path):
            continue
        info = source.local_file(path)
        remaining -= info.st_size
        if remaining < 0:
            raise ValueError("Withdrawal check exceeds local scan limit")
        with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            if not os.path.samestat(info, os.fstat(stream.fileno())):
                raise ValueError("Changed withdrawal history")
            left = info.st_size
            while left:
                data = stream.readline(min(left, MAX_LINE + 1))
                if not data or len(data) > MAX_LINE:
                    raise ValueError("Incomplete withdrawal check")
                left -= len(data)
                if not data.strip():
                    continue
                event = json.loads(data)
                if not isinstance(event, dict) or not isinstance(event.get("id"), str):
                    raise TypeError("Malformed withdrawal history")
                if event["id"] not in ids or event.get("source") != "wechat":
                    continue
                count += 1
                if count > MAX_VETOES:
                    raise ValueError("Too many withdrawal checks")
                at = event.get("t_start")
                if type(at) is not int:
                    raise TypeError("Invalid withdrawal time")
                if start <= at <= now:
                    yield event
            current = source.local_file(path)
            if (not os.path.samestat(info, current) or current.st_size < info.st_size
                    or info.st_size == current.st_size and current.st_mtime_ns != info.st_mtime_ns):
                raise ValueError("Changed withdrawal history")
