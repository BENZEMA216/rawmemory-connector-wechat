"""Local owner review. Named suggestions are recomputed, never written to the Hub."""
from __future__ import annotations

import argparse
import ctypes
import json
import os
import stat
import sys
import unicodedata
from bisect import bisect_left
from collections import Counter, defaultdict
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import group_sources as sources
import group_veto as guard
from sender_evidence import resolve

MAX_PAGE = 24
MAX_OUTPUT = 512 * 1024


def _fold(value):
    normalized = unicodedata.normalize("NFKC", value).casefold()
    return " ".join(normalized.split())


def _parameters(request):
    keys = {"query", "sender", "room", "include_inferred", "pending", "offset"}
    if not isinstance(request, dict) or set(request) - keys:
        raise ValueError("Unsupported query")
    for k in ("query", "sender", "room"):
        v = request.get(k, "")
        if not isinstance(v, str) or len(v) > 128 or not guard.printable(v):
            raise ValueError("Unsupported query")
    for k in ("include_inferred", "pending"):
        if k in request and type(request[k]) is not bool:
            raise ValueError("Invalid filter")
    offset = request.get("offset", 0)
    if type(offset) is not int or not 0 <= offset <= sources.MAX_ROWS:
        raise ValueError("Invalid offset")
    terms = tuple(dict.fromkeys(_fold(request.get("query", "")).split()))
    if len(terms) > 12:
        raise ValueError("Too many search terms")
    return (terms, _fold(request.get("room", "")), _fold(request.get("sender", "")),
            request.get("include_inferred", True), request.get("pending", False), offset)


def _corroboration(by_id, records):
    """Collapse a single full observation per channel, never two messages.

    Match already known speakers only. A close time or a matching preview
    alone cannot upgrade attribution. Repeated messages remain distinct.
    """
    groups = defaultdict(lambda: defaultdict(list))
    for k, entry in by_id.items():
        s = entry.signal
        actor, state, _, _ = records[k]
        if entry.own or s.truncated or entry.no_guess or not s.actor:
            continue
        if s.channel == "sidebar":
            if not 0 < s.end - s.at <= 60_000:
                continue
        elif state != "confirmed" or actor != s.actor:
            continue
        if not guard.substantial(s.text):
            continue
        groups[s.room, s.actor, s.text][s.channel].append((s.at, k))

    hidden = set()
    for channel_map in groups.values():
        screens = sorted(channel_map.pop("screen", ()))
        if not screens or not channel_map:
            continue
        for channel, observations in channel_map.items():
            pairs = defaultdict(list)
            for t, key in observations:
                if channel == "sidebar":
                    first, last = t, by_id[key].signal.end
                else:
                    first, last = t - 120_000, t + 120_001
                lo, hi = bisect_left(screens, (first,)), bisect_left(screens, (last,))
                if hi == lo + 1:
                    pairs[screens[lo][1]].append(key)
            for screen, candidates in pairs.items():
                if len(candidates) != 1:
                    continue
                actor, state, routes, support = records[screen]
                other = candidates[0]
                hidden.add(other)
                records[screen] = actor, state, tuple(sorted((*routes, channel))), (*support, other)
    return hidden


def _project(window, params, *, counts_only=False):
    terms, room, sender, infer, pending, offset = params
    evidence = resolve([x.signal for x in window.entries])
    # A reason to withhold content differs from a missing actor. Apply the
    # same filter before every surface, including neighbors, proof and counts.
    unsafe = {"invalid_signal", "blocked", "secret", "recalled", "placeholder", "duplicate_key_conflict"}
    by_id = {
        x.signal.key: x for x in window.entries
        if x.signal.key in evidence and evidence[x.signal.key].reason not in unsafe
    }
    visible = {}
    counts, channels, methods = Counter(), Counter(), Counter()
    records, seen, hidden, reasons = {}, set(), set(), {}
    for item in by_id.values():
        s = item.signal
        decision = evidence.get(s.key)
        state, actor, routes, support = "unknown", "", (), ()
        if item.own:
            actor, state = "self", "confirmed"
        elif (decision and decision.state == "confirmed" and s.actor and decision.name == s.actor
              and s.channel != "sidebar"):
            state, actor, routes = "confirmed", s.actor, (s.channel,)
        elif (decision and decision.state == "inferred" and s.channel == "screen"
              and not item.no_guess and not s.actor and decision.name and decision.evidence and window.links != "unavailable"):
            refs = tuple(dict.fromkeys(decision.evidence))
            if all(k in by_id and by_id[k].signal.room == s.room for k in refs):
                state, actor, routes = "inferred", decision.name, decision.routes
                support = tuple(k for k in refs if k != s.key)
        if s.channel == "screen" and not item.own:
            counts[state] += 1
            if state == "inferred":
                methods.update(set(routes))
        channels[s.channel] += 1
        if state == "inferred" and not infer:
            state, actor, routes, support = "unknown", "", (), ()
        records[s.key] = (actor, state, routes, support)
        reasons[s.key] = decision.reason if decision and state == decision.state else ""
        # Collapse only a corroborating observation of this exact message.
        # Equal short replies and different people retain their own identities.
        for k in support:
            ref = by_id[k].signal
            if (ref.channel != "screen" and ref.actor == actor and ref.text == s.text
                    and not ref.truncated and abs(ref.at - s.at) <= 120_000):
                if k in seen:
                    hidden.discard(k)
                else:
                    hidden.add(k)
                    seen.add(k)
    summary = {
        "screen_peers": sum(counts.values()), "confirmed": counts["confirmed"],
        "inferred": counts["inferred"], "unknown": counts["unknown"],
        "channels": dict(channels), "routes": dict(methods), "links": window.links, "limited": window.limited,
    }
    if counts_only:
        return summary
    hidden.update(_corroboration(by_id, records))
    matches = []
    for k, item in by_id.items():
        if k in hidden:
            continue
        s = item.signal
        actor, state, _, _ = records[k]
        visible.setdefault(s.room, []).append(k)
        if pending and (state != "unknown" or s.channel != "screen"):
            continue
        name = "我 self" if item.own else _fold(actor)
        title = _fold(item.title)
        if room and room not in title or sender and sender not in name:
            continue
        if terms:
            body = _fold(item.original or s.text)
            if not all(t in body or t in title or t in name for t in terms):
                continue
        matches.append(k)
    matches.sort(key=lambda k: (by_id[k].signal.at, k), reverse=True)
    neighbors = {}
    for keys in visible.values():
        keys.sort(key=lambda k: (by_id[k].signal.at, k))
        for i, k in enumerate(keys):
            neighbors[k] = keys[max(0, i - 1):i] + keys[i + 1:i + 2]

    def brief(key, length):
        obs = by_id[key]
        sig = obs.signal
        actor, state, routes, _ = records[key]
        # Show the actual preview as evidence, including any observed prefix.
        body = obs.original if sig.channel == "sidebar" else sig.text
        return {
            "at": sig.at, "end": sig.end, "channel": sig.channel,
            "actor": actor, "state": state, "text": body[:length],
            "truncated": sig.truncated or len(body) > length, "routes": list(routes), "reason": reasons[key],
        }

    page = []
    for k in matches[offset:offset + MAX_PAGE]:
        row = by_id[k]
        detail = brief(k, 1200)
        detail["room"] = row.title
        detail["proof"] = [brief(other, 150) for other in records[k][3][:4]]
        detail["nearby"] = [brief(other, 180) for other in neighbors[k]
                            if other not in records[k][3] and abs(row.signal.at - by_id[other].signal.at) <= 20 * 60_000]
        page.append(detail)
    return {"status": "ok", "summary": summary, "total": len(matches), "items": page}


def search(root: Path, request):
    params = _parameters(request)
    return sources.checked_read(root, lambda window: _project(window, params))


def status(root: Path):
    return sources.checked_read(root, lambda window: _project(window, _parameters({}), counts_only=True))


def _owner_pipe(root: Path):
    """Never write chat results to a terminal, a file, or a Workbench action log."""
    home = Path.home() / ".local/share/context-hub-v2"
    plugin = home / "plugins" / sources.source.PLUGIN
    if (sys.platform != "darwin" or root != home or Path(__file__).resolve() != plugin / "maintenance/group_recall.py"
            or not all(stat.S_ISFIFO(os.fstat(fd).st_mode) for fd in (0, 1))):
        return False
    path = ctypes.create_string_buffer(4096)
    count = ctypes.CDLL("/usr/lib/libproc.dylib").proc_pidpath(os.getppid(), path, len(path))
    return count > 0 and path.value == os.fsencode(plugin / "bin/wechat-connector-helper")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-dir", type=Path, required=True)
    parser.add_argument("--owner-pipe", action="store_true")
    args = parser.parse_args()
    try:
        if not args.owner_pipe:
            data = {"status": "ok", **status(args.data_dir)}
        else:
            if not _owner_pipe(args.data_dir):
                raise ValueError
            payload = sys.stdin.buffer.read(4097)
            if len(payload) > 4096:
                raise ValueError
            request = json.loads(payload, object_pairs_hook=sources._unique)
            data = search(args.data_dir, request)
            if not _owner_pipe(args.data_dir):
                raise ValueError
        output = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode()
        if len(output) > MAX_OUTPUT:
            raise ValueError
        sys.stdout.buffer.write(output)
        return 0
    except Exception:  # noqa: BLE001 - the process boundary cannot emit exception text
        # Exceptions may contain titles or search terms. Report only a closed status.
        sys.stdout.buffer.write(b'{"status":"unavailable"}')
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
