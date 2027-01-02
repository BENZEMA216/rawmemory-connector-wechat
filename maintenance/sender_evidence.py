"""Pure deterministic sender evidence resolver for WeChat group signals.

Zero I/O, zero database access, zero wall-clock reads, zero stdout/logging.
Python 3.9+ compatible via postponed annotations.
"""

from __future__ import annotations

import bisect
import heapq
import re
import unicodedata
from collections import Counter, defaultdict
from dataclasses import dataclass

VALID_CHANNELS = frozenset({"screen", "notification", "catchup", "sidebar", "archive"})
DIRECT_CHANNELS = frozenset({"screen", "notification", "catchup", "archive"})
ROUTE_FAMILIES = {
    "archive": "archive",
    "avatar": "avatar",
    "catchup": "notification_family",
    "notification": "notification_family",
    "screen": "screen",
    "sidebar": "sidebar",
}
_DISPLAY_CHANNEL_PRIORITY = {
    "archive": 0,
    "notification": 1,
    "catchup": 2,
    "screen": 3,
    "sidebar": 4,
}

# Conservative time thresholds in milliseconds.
NOTIFICATION_LEAD_MS = 60_000
NOTIFICATION_LAG_MS = 600_000
ARCHIVE_LEAD_MS = 60_000
ARCHIVE_LAG_MS = 1_800_000
SCREEN_WINDOW_MS = 600_000
SIDEBAR_EXACT_MAX_MS = 60_000
SIDEBAR_FINE_MAX_MS = 120_000
CONFLICT_WINDOW_MS = 3_600_000
REPEATED_PHRASE_SPAN_MS = 120_000

MAX_ACTOR_LEN = 64
MAX_AVATAR_LEN = 128
MAX_EVIDENCE_KEYS = 8
MAX_EVIDENCE_PER_ROUTE = 2
MIN_SUBSTANTIAL_WEIGHT = 12
MIN_SUBSTANTIAL_UNIQUE = 4

_ELLIPSIS_RE = re.compile(r"(?:\.{2,}|[…⋯]+|·{3,}|•{3,}|(?:\.[ \t]+){2}\.)\s*$")
_PREFIXES_RE = re.compile(r"^(?:\[(?:\d+条|有人@我)]\s*)+")
_RECALL_RE = re.compile(
    r"撤回了?一条消息|撤回了?消息|消息已撤回|recalled\s+(?:a|this)\s+message|message\s+(?:was\s+)?recalled"
    r"|withdrew\s+a\s+message|<\s*revokemsg\b|type\s*=\s*['\"]revokemsg['\"]",
    re.IGNORECASE,
)
_DRAFT_RE = re.compile(
    r"(?:^|[:：])\s*(?:[\[({【「『]\s*(?:草稿|draft)\s*[\])}】」』]?|(?:草稿|draft)\s*[\])}】」』:：])",
    re.IGNORECASE,
)
_MASKED_RE = re.compile(
    r"^(?:\[(?:图片|语音|视频|动画表情|表情|文件|视频通话|语音通话|photo|image|sticker|emoji|voice|video|file)\]"
    r"|(?:你|您)?(?:收到|有)了?一条新?消息[。！!]?|(?:you have received a )?new message[.!]?"
    r"|(?:你|您)?有(?:一|\d+)条未读消息[。！!]?)$",
    re.IGNORECASE,
)
_NON_TEXT_PLACEHOLDER_RE = re.compile(
    r"^\s*(?:"
    r"\[(?:图片|语音|视频|动画表情|表情|文件|语音通话|视频通话|通话|语音转写|分享链接|分享|链接|卡片|位置|定位|"
    r"红包|微信红包|转账|名片|个人名片|公众号名片|小程序|聊天记录|合并转发|视频号|音乐|收藏|拍了拍|"
    r"photo|image|img|picture|sticker|emoji|voice|audio|video|file|attachment|location|link|card|share|"
    r"voice\s*call|video\s*call|call|red\s*packet|transfer|contact(?:\s*card)?|mini\s*program|chat\s*history|draft|草稿)\]"
    r"|【(?:图片|语音|视频|动画表情|表情|文件|语音通话|视频通话|红包|微信红包|转账|名片|小程序|位置|聊天记录|合并转发|草稿|draft)】"
    r")(?:\s|$|[:：·\-—])",
    re.IGNORECASE,
)

# High-confidence secret and credential patterns aligned with connector privacy guards.
_HIGH_CONFIDENCE_SECRET_RE = re.compile(
    r"-----BEGIN\s+[A-Z0-9 ]*PRIVATE\s+KEY-----"
    r"|(?<![A-Za-z0-9_])(?:sk-[A-Za-z0-9_-]{16,}|(?:sk|pk|rk)_(?:live|test)_[A-Za-z0-9]{16,}"
    r"|(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|glpat-[A-Za-z0-9_-]{16,}"
    r"|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{20,}"
    r"|(?:AKIA|ASIA|ABIA|ACCA)[0-9A-Z]{16}|LTAI[A-Za-z0-9]{12,}|AKID[A-Za-z0-9]{16,}"
    r"|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})"
    r"|https?://[^/\s:@]+:[^/\s@]+@"
)
_URL_SECRET_PARAM_RE = re.compile(
    r"[?&](?:access_token|refresh_token|auth_token|id_token|token|api_key|apikey|secret|"
    r"client_secret|password|passwd|pwd|private_key|signature|sig)=[^&\s#]{6,}",
    re.IGNORECASE,
)
_BEARER_SECRET_RE = re.compile(r"(?<![A-Za-z0-9_])Bearer\s+[A-Za-z0-9._~+/=-]{16,}", re.IGNORECASE)
_CREDENTIAL_RE = re.compile(
    r"验证码|校验码|动态(?:口令|密码|码)|一次性密码|登录码|安全码|密码\s*[:：=]"
    r"|(?<![a-z0-9_])(?:otp|passcode|verification\s+code|login\s+code|one[- ]time\s+(?:password|code))(?![a-z0-9_])"
    r"|(?<![a-z0-9_])(?:password|passwd|pwd|api[_ -]?key|(?:access[_ -]?|refresh[_ -]?|auth[_ -]?)?token|secret|pin|2fa)"
    r"(?![a-z0-9_])\s*(?:[:=]|is\b|是|为)"
    r"|(?:口令|密码|密钥|令牌)\s*(?:[:=]|是|为)"
    r"|^\s*(?:\d[ \t-]?){4,10}\s*$",
    re.IGNORECASE,
)
_VALUE_LABEL_RE = re.compile(
    r"(?<![a-z0-9_])(?:2fa|mfa|totp|auth\s+code|security\s+code|access\s+code)(?![a-z0-9_])"
    r"\s*(?:[:=]|is\b|是|为)\s*\S+"
    r"|(?<![a-z0-9_])(?!(?:max|prompt|input|output|total)_token\s*[:=]\s*\d{1,9}(?![a-z0-9_./+-]))"
    r"(?:[a-z0-9_-]+_)?(?:token|secret|api[_-]?key|access[_-]?key|private[_-]?key)(?![a-z0-9_])\s*[:=]\s*\S+"
    r"|(?:秘钥|授权码)\s*[:=是为]\s*\S+"
    r"|(?:口令码?|用码|授权码|密码|密钥|秘钥|令牌|(?<![a-z0-9_])(?:pin|mfa|2fa|totp|(?<!error )(?<!zip )code))"
    r"\s*(?:[:=是为]|is\b)?\s*(?:\d[ \t-]?){4,10}(?!\d)"
    r"|(?<!\d)(?:\d[ \t-]?){4,10}\s*(?:is\s+(?:your\s+)?|是你的)"
    r"(?:(?:access|auth|security|login|one[- ]time)\s+)?(?:code|pin|mfa|2fa|totp)\b",
    re.IGNORECASE,
)

_RESERVED_ACTORS = frozenset(
    {
        "",
        "unknown",
        "未知",
        "匿名",
        "anonymous",
        "none",
        "null",
        "n/a",
        "na",
        "self",
        "me",
        "myself",
        "我",
        "自己",
        "本人",
        "我自己",
        "peer",
        "other",
        "sender",
        "member",
        "user",
        "contact",
        "friend",
        "对方",
        "群成员",
        "成员",
        "联系人",
        "好友",
        "他人",
        "某人",
        "有人",
        "群主",
        "管理员",
        "群管理员",
        "房主",
        "主持",
        "主持人",
        "系统",
        "系统消息",
        "通知",
        "服务通知",
        "订阅号",
        "微信团队",
        "文件传输助手",
        "owner",
        "group owner",
        "group_owner",
        "admin",
        "administrator",
        "group admin",
        "group_admin",
        "moderator",
        "mod",
        "host",
        "role",
        "system",
        "bot",
        "assistant",
        "wechat",
        "wechat team",
        "file transfer",
    }
)

_GENERIC_PHRASES = frozenset(
    {
        "收到谢谢",
        "好的收到",
        "好的没问题",
        "好的知道了",
        "收到马上看",
        "收到马上处理",
        "谢谢大家",
        "大家辛苦了",
        "各位辛苦了",
        "新年快乐",
        "中秋快乐",
        "生日快乐",
        "周末愉快",
        "早安各位",
        "晚安各位",
        "欢迎新同学",
        "欢迎加入",
        "恭喜恭喜",
        "同意上述意见",
        "我这边没问题",
        "没有问题",
        "好的收到谢谢",
        "收到好的谢谢",
        "辛苦了谢谢",
        "congratulations",
        "acknowledgement",
        "understood",
        "thankyouverymuch",
        "thankyousomuch",
        "thanksalot",
        "thankseveryone",
        "soundsgoodtome",
        "looksgoodtome",
        "noproblematall",
        "happynewyear",
        "happybirthday",
        "goodmorningeveryone",
        "haveagoodweekend",
        "welcometothegroup",
        "youarewelcome",
        "gotitthanks",
        "notedwiththanks",
        "makessensetome",
        "pleaseseeattached",
        "onmywaynow",
    }
)

_HAN_RE = re.compile(r"([\u3400-\u9fff\uf900-\ufaff\U00020000-\U000323af])\s+([a-zA-Z0-9])")
_HAN_REV_RE = re.compile(r"([a-zA-Z0-9])\s+([\u3400-\u9fff\uf900-\ufaff\U00020000-\U000323af])")


@dataclass(frozen=True, repr=False)
class Signal:
    key: str
    room: str
    channel: str
    at: int
    text: str
    actor: str = ""
    avatar: str = ""
    end: int = 0
    truncated: bool = False
    blocked: bool = False


@dataclass(frozen=True, repr=False)
class Resolution:
    state: str
    name: str = ""
    routes: tuple[str, ...] = ()
    evidence: tuple[str, ...] = ()
    reason: str = ""


def _unknown(reason: str) -> Resolution:
    return Resolution(state="unknown", name="", routes=(), evidence=(), reason=reason)


def _is_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _has_bad_control(text: str, *, allow_newlines: bool) -> bool:
    for ch in text:
        cat = unicodedata.category(ch)
        if cat == "Cs":
            return True
        if cat == "Cc":
            if allow_newlines and ch in "\n\r\t":
                continue
            return True
    return False


def _strip_all_cf(text: str) -> str:
    return "".join(ch for ch in text if unicodedata.category(ch) != "Cf")


def _strip_non_zwj_cf(text: str) -> str:
    return "".join(ch for ch in text if ch == "\u200d" or unicodedata.category(ch) != "Cf")


def _is_cjk_char(ch: str) -> bool:
    cp = ord(ch)
    return (
        0x3040 <= cp <= 0x30FF
        or 0x3400 <= cp <= 0x4DBF
        or 0x4E00 <= cp <= 0x9FFF
        or 0xAC00 <= cp <= 0xD7AF
        or 0xF900 <= cp <= 0xFAFF
        or 0x20000 <= cp <= 0x323AF
    )


def _has_readable_token(text: str) -> bool:
    for ch in text:
        if ch.isalnum() or _is_cjk_char(ch):
            return True
        if ord(ch) >= 0x1F000 and unicodedata.category(ch) == "So":
            return True
    return False


def _compact_mixed(text: str) -> str:
    text = _HAN_RE.sub(r"\1\2", text)
    return _HAN_REV_RE.sub(r"\1\2", text)


def _normalize_text(raw: str) -> str:
    clean = _strip_all_cf(unicodedata.normalize("NFKC", raw))
    clean = _PREFIXES_RE.sub("", clean.strip())
    return _compact_mixed(" ".join(clean.split())).casefold()


def _contains_secret(raw: str) -> bool:
    if not raw:
        return False
    plain = _strip_all_cf(unicodedata.normalize("NFKC", raw))
    if not plain:
        return False
    spaced = re.sub(r"[ \t]+", " ", plain)
    return bool(
        _HIGH_CONFIDENCE_SECRET_RE.search(plain)
        or _URL_SECRET_PARAM_RE.search(plain)
        or _BEARER_SECRET_RE.search(spaced)
        or _CREDENTIAL_RE.search(spaced)
        or _VALUE_LABEL_RE.search(spaced)
    )


def _is_recalled(raw: str) -> bool:
    plain = _strip_all_cf(unicodedata.normalize("NFKC", raw))
    return bool(_RECALL_RE.search(plain))


def _is_truncated(raw: str, flag: bool) -> bool:
    if flag:
        return True
    plain = _strip_all_cf(raw).strip()
    if not plain:
        return False
    return bool(_ELLIPSIS_RE.search(plain) or _ELLIPSIS_RE.search(unicodedata.normalize("NFKC", plain)))


def _is_placeholder(raw: str) -> bool:
    plain = _strip_all_cf(unicodedata.normalize("NFKC", raw)).strip()
    if not plain:
        return True
    unbadged = _PREFIXES_RE.sub("", plain).strip()
    if not unbadged or not _has_readable_token(unbadged):
        return True
    return bool(
        _DRAFT_RE.search(unbadged)
        or _MASKED_RE.fullmatch(unbadged)
        or _NON_TEXT_PLACEHOLDER_RE.match(unbadged)
    )


def _is_substantial_text(norm_text: str) -> bool:
    if not norm_text:
        return False
    cjk_count = 0
    other_alnum = 0
    core_chars: list[str] = []
    for ch in norm_text:
        if _is_cjk_char(ch):
            cjk_count += 1
            core_chars.append(ch)
        elif ch.isalnum():
            other_alnum += 1
            core_chars.append(ch)
    if not core_chars:
        return False
    core = "".join(core_chars)
    if core.isdigit():
        return False
    if core in _GENERIC_PHRASES:
        return False
    weight = cjk_count * 2 + other_alnum
    if weight < MIN_SUBSTANTIAL_WEIGHT:
        return False
    if len(set(core_chars)) < MIN_SUBSTANTIAL_UNIQUE:
        return False
    if cjk_count == 0:
        words = [w for w in re.findall(r"[a-z0-9]+", norm_text) if w]
        if not words:
            return False
        if len(words) == 1 and (len(words[0]) < 14 or len(set(words[0])) < 6):
            return False
        if len(words) >= 2 and len(set(words)) == 1:
            return False
    else:
        # Reject purely repeated short CJK chunks such as "测试测试测试测试".
        if len(core) >= 4:
            for unit in (1, 2, 3):
                if len(core) % unit == 0 and core[:unit] * (len(core) // unit) == core:
                    return False
    return True


def _clean_actor(raw: str) -> tuple[str, str, str]:
    """Return (kind, display, actor_key) where kind in {'empty', 'valid', 'reserved'}."""
    if raw == "":
        return "empty", "", ""
    if _has_bad_control(raw, allow_newlines=False):
        return "reserved", "", ""
    display = " ".join(_strip_non_zwj_cf(raw).split())
    folded_raw = " ".join(_strip_all_cf(unicodedata.normalize("NFKC", raw)).split())
    actor_key = folded_raw.casefold()
    if not display or not actor_key or len(display) > MAX_ACTOR_LEN:
        return "reserved", "", ""
    if actor_key in _RESERVED_ACTORS:
        return "reserved", "", ""
    if actor_key.isdigit() or actor_key.startswith(("http://", "https://")):
        return "reserved", "", ""
    if not _has_readable_token(display):
        return "reserved", "", ""
    if (
        _DRAFT_RE.search(folded_raw)
        or _MASKED_RE.fullmatch(folded_raw)
        or _NON_TEXT_PLACEHOLDER_RE.match(folded_raw)
        or _RECALL_RE.search(folded_raw)
    ):
        return "reserved", "", ""
    if (folded_raw.startswith("[") and folded_raw.endswith("]")) or (
        folded_raw.startswith("【") and folded_raw.endswith("】")
    ):
        return "reserved", "", ""
    return "valid", display, actor_key


def _clean_avatar(raw: str) -> str:
    if not raw or _has_bad_control(raw, allow_newlines=False):
        return ""
    stripped = raw.strip()
    if not stripped or len(stripped) > MAX_AVATAR_LEN:
        return ""
    return stripped


@dataclass(frozen=True, repr=False)
class _Parsed:
    signal: Signal
    channel: str
    room: str
    at: int
    end: int
    norm_text: str
    substantial: bool
    actor_kind: str
    actor_display: str
    actor_key: str
    avatar: str
    exclusion: str


class _SortedActorSeries:
    """Time-sorted actor array supporting O(log K) unanimous/conflict range queries."""

    def __init__(self, entries: list[tuple[int, str, str, str]]) -> None:
        # entries: (at, key, actor_key, actor_display)
        entries.sort(key=lambda x: (x[0], x[1]))
        self.times = [e[0] for e in entries]
        self.keys = [e[1] for e in entries]
        self.actor_keys = [e[2] for e in entries]
        self.actor_displays = [e[3] for e in entries]
        n = len(entries)
        next_diff = [n] * n
        for i in range(n - 2, -1, -1):
            next_diff[i] = next_diff[i + 1] if self.actor_keys[i] == self.actor_keys[i + 1] else i + 1
        self.next_diff = next_diff

    def query(self, lo: int, hi: int, target_at: int, *, limit: int = MAX_EVIDENCE_PER_ROUTE) -> tuple[int, str, tuple[str, ...], tuple[str, ...]]:
        """Return (status, actor_key, displays, keys). status: 0=empty, 1=unanimous, 2=conflict."""
        left = bisect.bisect_left(self.times, lo)
        right = bisect.bisect_right(self.times, hi)
        if left >= right:
            return 0, "", (), ()
        if self.next_diff[left] < right:
            return 2, "", (), ()
        actor_key = self.actor_keys[left]
        mid = bisect.bisect_left(self.times, target_at, left, right)
        cand_start = max(left, mid - limit)
        cand_end = min(right, mid + limit)
        picked = sorted(
            range(cand_start, cand_end),
            key=lambda idx: (abs(self.times[idx] - target_at), self.times[idx], self.keys[idx]),
        )[:limit]
        return (
            1,
            actor_key,
            tuple(self.actor_displays[idx] for idx in picked),
            tuple(self.keys[idx] for idx in picked),
        )


class _SortedAvatarSeries:
    """Time-sorted non-empty avatar array on confirmed screen signals for O(log K) mismatch checks."""

    def __init__(self, entries: list[tuple[int, str]]) -> None:
        entries.sort()
        self.times = [e[0] for e in entries]
        self.avatars = [e[1] for e in entries]
        n = len(entries)
        next_diff = [n] * n
        for i in range(n - 2, -1, -1):
            next_diff[i] = next_diff[i + 1] if self.avatars[i] == self.avatars[i + 1] else i + 1
        self.next_diff = next_diff

    def has_other_avatar(self, lo: int, hi: int, target_avatar: str) -> bool:
        left = bisect.bisect_left(self.times, lo)
        right = bisect.bisect_right(self.times, hi)
        if left >= right:
            return False
        if self.avatars[left] != target_avatar:
            return True
        return self.next_diff[left] < right


class _SidebarSegmentIndex:
    """Sweep-line interval index for half-open [at, end) sidebar intervals in O(M log M) build, O(log M) query."""

    def __init__(self, intervals: list[tuple[int, int, str, str, str]]) -> None:
        # intervals: (at, end, key, actor_key, actor_display)
        self.coords: list[int] = []
        # Each segment entry: (status, actor_key, actor_display, has_exact_minute, rep_key)
        self.segments: list[tuple[int, str, str, bool, str]] = []
        if not intervals:
            return
        events: list[tuple[int, int, int]] = []
        for idx, (at, end, _, _, _) in enumerate(intervals):
            events.append((at, 1, idx))
            events.append((end, -1, idx))
        events.sort(key=lambda e: (e[0], e[1], e[2]))

        active_indices: set[int] = set()
        actor_counts: Counter[str] = Counter()
        exact_counts: Counter[str] = Counter()
        actor_heaps: dict[str, list[tuple[int, int, int, str, int]]] = defaultdict(list)

        n_events = len(events)
        pos = 0
        while pos < n_events:
            coord = events[pos][0]
            while pos < n_events and events[pos][0] == coord:
                _, delta, idx = events[pos]
                at, end, key, actor_key, _ = intervals[idx]
                span = end - at
                is_exact = span <= SIDEBAR_EXACT_MAX_MS
                if delta == 1:
                    active_indices.add(idx)
                    actor_counts[actor_key] += 1
                    if is_exact:
                        exact_counts[actor_key] += 1
                    heapq.heappush(actor_heaps[actor_key], (0 if is_exact else 1, span, at, key, idx))
                else:
                    active_indices.discard(idx)
                    actor_counts[actor_key] -= 1
                    if actor_counts[actor_key] <= 0:
                        del actor_counts[actor_key]
                    if is_exact:
                        exact_counts[actor_key] -= 1
                        if exact_counts[actor_key] <= 0:
                            del exact_counts[actor_key]
                pos += 1

            self.coords.append(coord)
            num_actors = len(actor_counts)
            if num_actors == 0:
                self.segments.append((0, "", "", False, ""))
            elif num_actors > 1:
                self.segments.append((2, "", "", False, ""))
            else:
                only_actor = next(iter(actor_counts))
                heap = actor_heaps[only_actor]
                while heap and heap[0][4] not in active_indices:
                    heapq.heappop(heap)
                best_idx = heap[0][4]
                _, _, best_key, _, best_display = intervals[best_idx]
                self.segments.append((1, only_actor, best_display, exact_counts.get(only_actor, 0) > 0, best_key))

    def query(self, target_at: int) -> tuple[int, str, str, bool, str]:
        if not self.coords:
            return 0, "", "", False, ""
        seg = bisect.bisect_right(self.coords, target_at) - 1
        if seg < 0 or seg >= len(self.segments):
            return 0, "", "", False, ""
        return self.segments[seg]


class _BoolIntervalIndex:
    """Sweep-line presence index for half-open [at, end) intervals in O(M log M) build, O(log M) query."""

    def __init__(self, intervals: list[tuple[int, int]]) -> None:
        self.coords: list[int] = []
        self.present: list[bool] = []
        if not intervals:
            return
        events: list[tuple[int, int]] = []
        for at, end in intervals:
            events.append((at, 1))
            events.append((end, -1))
        events.sort()
        active = 0
        n = len(events)
        pos = 0
        while pos < n:
            coord = events[pos][0]
            while pos < n and events[pos][0] == coord:
                active += events[pos][1]
                pos += 1
            self.coords.append(coord)
            self.present.append(active > 0)

    def covers(self, target_at: int) -> bool:
        if not self.coords:
            return False
        seg = bisect.bisect_right(self.coords, target_at) - 1
        if seg < 0 or seg >= len(self.present):
            return False
        return self.present[seg]


@dataclass(frozen=True, repr=False)
class _AvatarProfile:
    observed_actors: frozenset[str]
    collided: bool
    actor_key: str
    actor_display: str
    distinct_count: int
    anchor_times: tuple[int, ...]
    anchor_keys: tuple[str, ...]

    def nearest_keys(self, target_at: int, *, limit: int = MAX_EVIDENCE_PER_ROUTE) -> tuple[str, ...]:
        n = len(self.anchor_keys)
        if n == 0:
            return ()
        mid = bisect.bisect_left(self.anchor_times, target_at)
        lo = max(0, mid - limit)
        hi = min(n, mid + limit)
        picked = sorted(
            range(lo, hi),
            key=lambda idx: (abs(self.anchor_times[idx] - target_at), self.anchor_times[idx], self.anchor_keys[idx]),
        )[:limit]
        return tuple(self.anchor_keys[idx] for idx in picked)


def _signals_identical(a: Signal, b: Signal) -> bool:
    return (
        a == b
        and type(a.at) is type(b.at)
        and type(a.end) is type(b.end)
        and type(a.truncated) is type(b.truncated)
        and type(a.blocked) is type(b.blocked)
    )


class _TextBucket:
    """Indexed same-room, same-substantial-text bucket supporting O(log K) resolution."""

    def __init__(self) -> None:
        self.unknown_screen_times: list[int] = []
        self._other_screen_avatars_raw: list[tuple[int, str]] = []
        self._channel_entries: dict[str, list[tuple[int, str, str, str]]] = {
            "notification": [],
            "catchup": [],
            "archive": [],
            "screen": [],
        }
        self._veto_entries: list[tuple[int, str, str, str]] = []
        self._active_actor_times_raw: dict[str, list[int]] = defaultdict(list)
        self._active_fine_sidebars_raw: list[tuple[int, int, str, str, str]] = []
        self._coarse_sidebars_raw: list[tuple[int, int]] = []
        self._all_actors_seen: set[str] = set()
        self._phrase_min_at: int | None = None
        self._phrase_max_at: int | None = None

        self.channel_series: dict[str, _SortedActorSeries] = {}
        self.veto_series: _SortedActorSeries = _SortedActorSeries([])
        self.other_screen_avatars: _SortedAvatarSeries = _SortedAvatarSeries([])
        self.active_fine_sidebar: _SidebarSegmentIndex = _SidebarSegmentIndex([])
        self.coarse_sidebar: _BoolIntervalIndex = _BoolIntervalIndex([])
        self.active_actor_times: dict[str, list[int]] = {}
        self.repeated_phrase: bool = False

    def note_phrase_time(self, at: int) -> None:
        if self._phrase_min_at is None or at < self._phrase_min_at:
            self._phrase_min_at = at
        if self._phrase_max_at is None or at > self._phrase_max_at:
            self._phrase_max_at = at

    def add_fine_sidebar_veto(
        self, at: int, end: int, key: str, actor_key: str, actor_display: str, *, active: bool
    ) -> None:
        """Index both closed endpoints [at, end - 1] for exact O(log K) 1h conflict-window intersection."""
        last = end - 1
        self._veto_entries.append((at, key, actor_key, actor_display))
        if last != at:
            self._veto_entries.append((last, key, actor_key, actor_display))
        if active:
            self._active_actor_times_raw[actor_key].append(at)
            if last != at:
                self._active_actor_times_raw[actor_key].append(last)

    def finalize(self) -> None:
        self.unknown_screen_times.sort()
        self.other_screen_avatars = _SortedAvatarSeries(self._other_screen_avatars_raw)
        for ch, raw in self._channel_entries.items():
            self.channel_series[ch] = _SortedActorSeries(raw)
        self.veto_series = _SortedActorSeries(self._veto_entries)
        self.active_actor_times = {ak: sorted(ts) for ak, ts in self._active_actor_times_raw.items()}
        self.active_fine_sidebar = _SidebarSegmentIndex(self._active_fine_sidebars_raw)
        self.coarse_sidebar = _BoolIntervalIndex(self._coarse_sidebars_raw)
        span_exceeded = (
            self._phrase_min_at is not None
            and self._phrase_max_at is not None
            and (self._phrase_max_at - self._phrase_min_at) > REPEATED_PHRASE_SPAN_MS
        )
        self.repeated_phrase = len(self._all_actors_seen) > 1 or span_exceeded

    def unknown_screen_count(self, lo: int, hi: int) -> int:
        return bisect.bisect_right(self.unknown_screen_times, hi) - bisect.bisect_left(self.unknown_screen_times, lo)

    def has_active_actor_in_range(self, actor_key: str, lo: int, hi: int) -> bool:
        ts = self.active_actor_times.get(actor_key)
        if not ts:
            return False
        idx = bisect.bisect_left(ts, lo)
        return idx < len(ts) and ts[idx] <= hi


def _parse_signal(sig: Signal) -> _Parsed:
    if (
        not isinstance(sig.room, str)
        or not sig.room.strip()
        or _has_bad_control(sig.room, allow_newlines=False)
        or not isinstance(sig.channel, str)
        or sig.channel not in VALID_CHANNELS
        or not _is_int(sig.at)
        or sig.at <= 0
        or not _is_int(sig.end)
        or sig.end < 0
        or (sig.end > 0 and sig.end < sig.at)
        or (sig.channel == "sidebar" and sig.end <= sig.at)
        or not isinstance(sig.text, str)
        or _has_bad_control(sig.text, allow_newlines=True)
        or not isinstance(sig.actor, str)
        or not isinstance(sig.avatar, str)
        or not isinstance(sig.truncated, bool)
        or not isinstance(sig.blocked, bool)
    ):
        return _Parsed(sig, "", "", 0, 0, "", False, "empty", "", "", "", "invalid_signal")

    actor_kind, actor_display, actor_key = _clean_actor(sig.actor)
    avatar = _clean_avatar(sig.avatar)
    norm_text = _normalize_text(sig.text)
    substantial = _is_substantial_text(norm_text)

    if sig.blocked:
        exclusion = "blocked"
    elif _is_recalled(sig.text):
        exclusion = "recalled"
    elif _contains_secret(sig.text) or (sig.actor and _contains_secret(sig.actor)):
        exclusion = "secret"
    elif _is_truncated(sig.text, sig.truncated):
        exclusion = "truncated"
    elif _is_placeholder(sig.text):
        exclusion = "placeholder"
    elif actor_kind == "reserved":
        exclusion = "reserved_actor"
    else:
        exclusion = ""

    return _Parsed(
        signal=sig,
        channel=sig.channel,
        room=sig.room,
        at=sig.at,
        end=sig.end,
        norm_text=norm_text,
        substantial=substantial,
        actor_kind=actor_kind,
        actor_display=actor_display,
        actor_key=actor_key,
        avatar=avatar,
        exclusion=exclusion,
    )


def _choose_display_name(candidates: list[tuple[int, str]]) -> str:
    """Deterministically choose canonical display spelling from (channel_priority, display) pairs."""
    counts = Counter(disp for _, disp in candidates)
    best_prio: dict[str, int] = {}
    for prio, disp in candidates:
        if disp not in best_prio or prio < best_prio[disp]:
            best_prio[disp] = prio
    return min(counts.keys(), key=lambda d: (best_prio[d], -counts[d], d))


def _bound_evidence(route_keys: dict[str, tuple[str, ...]], routes: tuple[str, ...]) -> tuple[str, ...]:
    """Build deterministic deduplicated evidence tuple bounded by MAX_EVIDENCE_KEYS.

    Guarantees at least one traceable key per active route when len(routes) <= MAX_EVIDENCE_KEYS.
    """
    ordered: list[str] = []
    seen: set[str] = set()
    # First pass: at least one key from every route in deterministic route order.
    for route in routes:
        for key in route_keys.get(route, ()):
            if key not in seen:
                seen.add(key)
                ordered.append(key)
                break
        if len(ordered) >= MAX_EVIDENCE_KEYS:
            return tuple(ordered)
    # Second pass: add remaining keys (e.g., second distinct avatar anchor) up to cap.
    for route in routes:
        for key in route_keys.get(route, ()):
            if key not in seen:
                seen.add(key)
                ordered.append(key)
                if len(ordered) >= MAX_EVIDENCE_KEYS:
                    return tuple(ordered)
    return tuple(ordered)


def resolve(signals: list[Signal]) -> dict[str, Resolution]:
    """Resolve direct and inferred sender attribution deterministically without I/O."""
    by_key: dict[str, Signal] = {}
    key_conflicts: dict[str, list[Signal]] = {}

    for sig in signals:
        if not isinstance(sig, Signal) or not isinstance(sig.key, str):
            continue
        if not sig.key.strip() or _has_bad_control(sig.key, allow_newlines=False):
            continue
        k = sig.key
        if k in key_conflicts:
            key_conflicts[k].append(sig)
        elif k in by_key:
            if not _signals_identical(by_key[k], sig):
                key_conflicts[k] = [by_key.pop(k), sig]
        else:
            by_key[k] = sig

    results: dict[str, Resolution] = {}
    parsed_items: list[_Parsed] = []

    for k in sorted(key_conflicts.keys()):
        results[k] = _unknown("duplicate_key_conflict")

    for k in sorted(by_key.keys()):
        parsed_items.append(_parse_signal(by_key[k]))

    # Step 1: Classify direct confirmations and collect unknown screen targets.
    confirmed_items: list[_Parsed] = []
    active_sidebars: list[_Parsed] = []
    unknown_screens: list[_Parsed] = []

    for item in parsed_items:
        key = item.signal.key
        if item.exclusion:
            results[key] = _unknown(item.exclusion)
            continue
        if item.actor_kind == "valid" and item.channel in DIRECT_CHANNELS:
            results[key] = Resolution(
                state="confirmed",
                name=item.actor_display,
                routes=(item.channel,),
                evidence=(key,),
                reason="direct_actor",
            )
            confirmed_items.append(item)
        elif item.channel == "sidebar":
            results[key] = _unknown("sidebar_evidence_only")
            if item.actor_kind == "valid":
                active_sidebars.append(item)
        elif item.channel == "screen" and item.actor_kind == "empty":
            unknown_screens.append(item)
        else:
            results[key] = _unknown("non_screen_unknown")

    if not unknown_screens:
        return dict(sorted(results.items()))

    # Step 2: Build room-scoped avatar index exclusively from direct screen signals.
    avatar_all_actors: dict[tuple[str, str], set[str]] = defaultdict(set)
    avatar_anchors_by_text: dict[tuple[str, str], dict[str, tuple[int, str]]] = defaultdict(dict)
    avatar_displays: dict[tuple[str, str], list[str]] = defaultdict(list)

    for item in parsed_items:
        if item.exclusion == "invalid_signal":
            continue
        if item.channel == "screen" and item.avatar and item.actor_kind == "valid":
            avatar_all_actors[(item.room, item.avatar)].add(item.actor_key)
    for conflict_group in key_conflicts.values():
        for raw_sig in conflict_group:
            p = _parse_signal(raw_sig)
            if p.exclusion != "invalid_signal" and p.channel == "screen" and p.avatar and p.actor_kind == "valid":
                avatar_all_actors[(p.room, p.avatar)].add(p.actor_key)

    for item in confirmed_items:
        if item.channel != "screen" or not item.avatar:
            continue
        av_key = (item.room, item.avatar)
        avatar_displays[av_key].append(item.actor_display)
        cur = avatar_anchors_by_text[av_key].get(item.norm_text)
        cand = (item.at, item.signal.key)
        if cur is None or cand < cur:
            avatar_anchors_by_text[av_key][item.norm_text] = cand

    avatar_index: dict[tuple[str, str], _AvatarProfile] = {}
    for av_key, actors in avatar_all_actors.items():
        observed = frozenset(actors)
        if len(observed) > 1:
            avatar_index[av_key] = _AvatarProfile(
                observed_actors=observed,
                collided=True,
                actor_key="",
                actor_display="",
                distinct_count=0,
                anchor_times=(),
                anchor_keys=(),
            )
            continue
        anchors = sorted(avatar_anchors_by_text.get(av_key, {}).values())
        if not anchors:
            continue
        only_actor = next(iter(observed))
        disp_counts = Counter(avatar_displays[av_key])
        best_display = min(disp_counts.keys(), key=lambda d: (-disp_counts[d], d))
        avatar_index[av_key] = _AvatarProfile(
            observed_actors=observed,
            collided=False,
            actor_key=only_actor,
            actor_display=best_display,
            distinct_count=len(anchors),
            anchor_times=tuple(a[0] for a in anchors),
            anchor_keys=tuple(a[1] for a in anchors),
        )

    # Step 3: Build room + substantial-text indexed buckets (only for texts needed by unknown screens).
    needed_text_keys = {(u.room, u.norm_text) for u in unknown_screens if u.substantial}
    text_buckets: dict[tuple[str, str], _TextBucket] = {tk: _TextBucket() for tk in needed_text_keys}

    if text_buckets:
        # Index active confirmed direct signals.
        for item in confirmed_items:
            if not item.substantial:
                continue
            bucket = text_buckets.get((item.room, item.norm_text))
            if bucket is None:
                continue
            entry = (item.at, item.signal.key, item.actor_key, item.actor_display)
            bucket._channel_entries[item.channel].append(entry)
            bucket._veto_entries.append(entry)
            bucket._active_actor_times_raw[item.actor_key].append(item.at)
            bucket._all_actors_seen.add(item.actor_key)
            bucket.note_phrase_time(item.at)
            if item.channel == "screen" and item.avatar:
                bucket._other_screen_avatars_raw.append((item.at, item.avatar))

        # Index active unknown screen targets.
        for item in unknown_screens:
            if not item.substantial:
                continue
            bucket = text_buckets[(item.room, item.norm_text)]
            bucket.unknown_screen_times.append(item.at)
            bucket.note_phrase_time(item.at)

        # Index active sidebar signals.
        for item in active_sidebars:
            if not item.substantial:
                continue
            bucket = text_buckets.get((item.room, item.norm_text))
            if bucket is None:
                continue
            span = item.end - item.at
            if span <= SIDEBAR_FINE_MAX_MS:
                sb_entry = (item.at, item.end, item.signal.key, item.actor_key, item.actor_display)
                bucket._active_fine_sidebars_raw.append(sb_entry)
                bucket.add_fine_sidebar_veto(
                    item.at, item.end, item.signal.key, item.actor_key, item.actor_display, active=True
                )
                bucket._all_actors_seen.add(item.actor_key)
                bucket.note_phrase_time(item.at)
            else:
                bucket._coarse_sidebars_raw.append((item.at, item.end))

        # Index blocked signals and duplicate-key conflicts for negative vetoes ONLY.
        for item in parsed_items:
            if item.exclusion != "blocked" or not item.substantial:
                continue
            bucket = text_buckets.get((item.room, item.norm_text))
            if bucket is None:
                continue
            if item.channel == "screen" and item.avatar:
                bucket._other_screen_avatars_raw.append((item.at, item.avatar))
            if item.channel == "screen" and item.actor_kind == "empty":
                bucket.unknown_screen_times.append(item.at)
                bucket.note_phrase_time(item.at)
            elif item.actor_kind == "valid":
                if item.channel == "sidebar":
                    if item.end - item.at <= SIDEBAR_FINE_MAX_MS:
                        bucket.add_fine_sidebar_veto(
                            item.at, item.end, item.signal.key, item.actor_key, item.actor_display, active=False
                        )
                        bucket._all_actors_seen.add(item.actor_key)
                else:
                    entry = (item.at, item.signal.key, item.actor_key, item.actor_display)
                    bucket._veto_entries.append(entry)
                    bucket._all_actors_seen.add(item.actor_key)

        for conflict_group in key_conflicts.values():
            for raw_sig in conflict_group:
                p = _parse_signal(raw_sig)
                if p.exclusion == "invalid_signal" or not p.substantial:
                    continue
                bucket = text_buckets.get((p.room, p.norm_text))
                if bucket is None:
                    continue
                if p.channel == "screen" and p.avatar:
                    bucket._other_screen_avatars_raw.append((p.at, p.avatar))
                if p.channel == "screen" and p.actor_kind == "empty":
                    bucket.unknown_screen_times.append(p.at)
                    bucket.note_phrase_time(p.at)
                elif p.actor_kind == "valid":
                    if p.channel == "sidebar":
                        if p.end - p.at <= SIDEBAR_FINE_MAX_MS:
                            bucket.add_fine_sidebar_veto(
                                p.at, p.end, p.signal.key, p.actor_key, p.actor_display, active=False
                            )
                            bucket._all_actors_seen.add(p.actor_key)
                    else:
                        entry = (p.at, p.signal.key, p.actor_key, p.actor_display)
                        bucket._veto_entries.append(entry)
                        bucket._all_actors_seen.add(p.actor_key)

        for bucket in text_buckets.values():
            bucket.finalize()

    # Step 4: Resolve each unknown screen signal in O(log N).
    for u in unknown_screens:
        results[u.signal.key] = _resolve_unknown_screen(u, avatar_index, text_buckets)

    return dict(sorted(results.items()))


def _resolve_unknown_screen(
    u: _Parsed,
    avatar_index: dict[tuple[str, str], _AvatarProfile],
    text_buckets: dict[tuple[str, str], _TextBucket],
) -> Resolution:
    av = avatar_index.get((u.room, u.avatar)) if u.avatar else None
    strong_av = av is not None and not av.collided and av.distinct_count >= 2
    isolated_av = av is not None and not av.collided and av.distinct_count == 1
    collided_av = av is not None and av.collided

    bucket = text_buckets.get((u.room, u.norm_text)) if u.substantial else None
    if bucket is None:
        if strong_av and av is not None:
            return Resolution(
                state="inferred",
                name=av.actor_display,
                routes=("avatar",),
                evidence=av.nearest_keys(u.at),
                reason="avatar_anchors",
            )
        if collided_av:
            return _unknown("avatar_collision")
        if isolated_av:
            return _unknown("isolated_avatar")
        return _unknown("weak_text" if not u.substantial else "no_evidence")

    veto_lo = u.at - CONFLICT_WINDOW_MS
    veto_hi = u.at + CONFLICT_WINDOW_MS

    # Query 1h conflict-window veto index (covers direct channels and fine sidebars,
    # including blocked and duplicate-key-conflicted actors).
    veto_status, veto_actor, _, _ = bucket.veto_series.query(veto_lo, veto_hi, u.at, limit=1)

    # Duplicate same-body target check: multiple unknown/blocked screen targets in window,
    # or another screen bubble in window with a different non-empty avatar.
    dup_unknown = bucket.unknown_screen_count(veto_lo, veto_hi) > 1
    diff_screen_avatar = bool(u.avatar) and bucket.other_screen_avatars.has_other_avatar(veto_lo, veto_hi, u.avatar)
    if dup_unknown or diff_screen_avatar:
        if strong_av and av is not None:
            if veto_status == 0 or (veto_status == 1 and av.actor_key == veto_actor):
                return Resolution(
                    state="inferred",
                    name=av.actor_display,
                    routes=("avatar",),
                    evidence=av.nearest_keys(u.at),
                    reason="avatar_anchors",
                )
            if veto_status == 2 and bucket.has_active_actor_in_range(av.actor_key, veto_lo, veto_hi):
                return Resolution(
                    state="inferred",
                    name=av.actor_display,
                    routes=("avatar",),
                    evidence=av.nearest_keys(u.at),
                    reason="avatar_anchors",
                )
            return _unknown("conflict")
        if collided_av and av is not None:
            if veto_status == 1 and veto_actor not in av.observed_actors:
                return _unknown("conflict")
            return _unknown("avatar_collision")
        if (isolated_av and av is not None
                and (veto_status == 2 or (veto_status == 1 and av.actor_key != veto_actor))):
            return _unknown("conflict")
        return _unknown("duplicate_target")

    # Query positive text channels within their conservative windows.
    channel_windows = (
        ("archive", u.at - ARCHIVE_LAG_MS, u.at + ARCHIVE_LEAD_MS),
        ("notification", u.at - NOTIFICATION_LAG_MS, u.at + NOTIFICATION_LEAD_MS),
        ("catchup", u.at - NOTIFICATION_LAG_MS, u.at + NOTIFICATION_LEAD_MS),
        ("screen", u.at - SCREEN_WINDOW_MS, u.at + SCREEN_WINDOW_MS),
    )

    text_conflict = False
    text_actors: set[str] = set()
    matched_text_routes: dict[str, tuple[str, ...]] = {}
    display_candidates: list[tuple[int, str]] = []

    for ch, lo, hi in channel_windows:
        status, actor_key, displays, keys = bucket.channel_series[ch].query(lo, hi, u.at)
        if status == 2:
            text_conflict = True
        elif status == 1:
            text_actors.add(actor_key)
            matched_text_routes[ch] = keys
            prio = _DISPLAY_CHANNEL_PRIORITY[ch]
            for disp in displays:
                display_candidates.append((prio, disp))

    sb_status, sb_actor, sb_disp, sb_exact, sb_key = bucket.active_fine_sidebar.query(u.at)
    sidebar_ambiguous = False
    if sb_status == 2:
        text_conflict = True
    elif sb_status == 1:
        text_actors.add(sb_actor)
        matched_text_routes["sidebar"] = (sb_key,)
        display_candidates.append((_DISPLAY_CHANNEL_PRIORITY["sidebar"], sb_disp))
        sidebar_ambiguous = (not sb_exact) or bucket.repeated_phrase

    # Fold in wider 1h conflict-window veto (direct channels + fine sidebars, active + blocked).
    if veto_status == 2:
        text_conflict = True
    elif veto_status == 1:
        text_actors.add(veto_actor)

    if len(text_actors) > 1:
        text_conflict = True

    if text_conflict:
        # Multi-sender repeated text in window: text route is vetoed.
        # A strong uncollided avatar can disambiguate ONLY if its actor actually appears
        # among the active conflict-window senders (otherwise direct contradiction -> conflict).
        if strong_av and av is not None and bucket.has_active_actor_in_range(av.actor_key, veto_lo, veto_hi):
            return Resolution(
                state="inferred",
                name=av.actor_display,
                routes=("avatar",),
                evidence=av.nearest_keys(u.at),
                reason="avatar_anchors",
            )
        return _unknown("conflict")

    text_actor = next(iter(text_actors)) if text_actors else ""

    # Cross-check avatar compatibility against text candidate (if any).
    if text_actor and av is not None:
        if av.collided:
            if text_actor not in av.observed_actors:
                return _unknown("conflict")
        elif av.actor_key != text_actor:
            return _unknown("conflict")

    # Determine final candidate actor and eligible routes.
    cand_actor = text_actor or (av.actor_key if (strong_av or isolated_av) and av is not None else "")
    if not cand_actor:
        if collided_av:
            return _unknown("avatar_collision")
        if bucket.coarse_sidebar.covers(u.at):
            return _unknown("coarse_sidebar")
        return _unknown("no_evidence")

    route_keys: dict[str, tuple[str, ...]] = dict(matched_text_routes)
    has_strong_route = False

    for ch in ("archive", "notification", "catchup", "screen"):
        if ch in route_keys:
            has_strong_route = True
    if "sidebar" in route_keys and not sidebar_ambiguous:
        has_strong_route = True

    if strong_av and av is not None:
        route_keys["avatar"] = av.nearest_keys(u.at)
        display_candidates.append((5, av.actor_display))
        has_strong_route = True
    elif isolated_av and av is not None:
        av_keys = av.nearest_keys(u.at, limit=1)
        # Do not double-count a single screen signal as both a screen text match and an isolated avatar.
        sole_same_signal = (
            set(route_keys.keys()) == {"screen"}
            and len(route_keys["screen"]) == 1
            and av_keys == route_keys["screen"]
        )
        if not sole_same_signal:
            route_keys["avatar"] = av_keys
            display_candidates.append((5, av.actor_display))

    families = {ROUTE_FAMILIES[r] for r in route_keys}
    promoted = has_strong_route or len(families) >= 2

    if not promoted:
        if collided_av:
            return _unknown("avatar_collision")
        if isolated_av and "sidebar" not in route_keys:
            return _unknown("isolated_avatar")
        if "sidebar" in route_keys and sidebar_ambiguous:
            return _unknown("ambiguous_sidebar")
        if bucket.coarse_sidebar.covers(u.at):
            return _unknown("coarse_sidebar")
        return _unknown("no_evidence")

    routes = tuple(sorted(route_keys.keys()))
    evidence = _bound_evidence(route_keys, routes)
    name = _choose_display_name(display_candidates)
    if len(families) >= 2:
        reason = "corroborated"
    elif routes == ("avatar",):
        reason = "avatar_anchors"
    else:
        reason = "text_match"
    return Resolution(
        state="inferred",
        name=name,
        routes=routes,
        evidence=evidence,
        reason=reason,
    )
