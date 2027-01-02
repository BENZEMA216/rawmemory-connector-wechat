"""Read-only local inputs shared by owner reconciliation and opt-in catch-up."""

from __future__ import annotations

import json
import math
import os
import plistlib
import re
import sqlite3
import stat
import sys
import unicodedata
from collections import Counter
from contextlib import closing
from dataclasses import dataclass, replace
from hashlib import sha1, sha256
from pathlib import Path
from xml.parsers.expat import ExpatError

from context_collectors import capture_audit
from context_collectors.capture_messages import _check_im
from context_hub.atomic_io import read_regular_bytes_bounded
from context_hub.capture_intervals import pause_windows
from context_hub.models import now_ms
from context_hub.personal_mode import read_mode
from context_hub.privacy import OUTBOUND_SENSITIVE_PATTERNS, detect_secrets

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from sync_inbox import load_plugin_config, validate_plugin_config

PLUGIN = "rawmemory-connector-wechat"
NOTIFICATIONS = Path.home() / "Library/Group Containers/group.com.apple.usernoted/db2/db"
APPLE_EPOCH = 978307200
SYSTEM = frozenset(
    [
        "微信",
        "wechat",
        "搜索",
        "search",
        "聊天",
        "通讯录",
        "收藏",
        "朋友圈",
        "视频号",
        "看一看",
        "搜一搜",
        "小程序",
        "图片查看",
        "图片与视频",
        "文件预览",
        "设置",
        "偏好设置",
        "更多",
        "置顶",
        "折叠置顶聊天",
        "聊天记录",
        "订阅号消息",
        "服务通知",
        "微信团队",
        "腾讯新闻",
        "微信运动",
        "公众号",
        "微信当前窗口",
        "登录",
        "微信登录",
        "语音通话",
        "视频通话",
        "详情",
        "群聊的聊天记录",
        "合并转发的聊天记录",
        "收藏详情",
        "消息详情",
        "资料设置",
        "朋友权限",
        "发现",
        "文件",
        "图片",
        "视频",
        "链接",
        "音乐",
        "新建群聊",
        "选择联系人",
        "moments",
        "channels",
        "miniprogram",
        "settings",
        "preferences",
        "favorites",
    ]
)
MASKED = re.compile(
    r"\[(?:图片|语音|视频|动画表情|表情|文件|视频通话|语音通话|photo|image|sticker|emoji|voice|video|file)]"
    r"|(?:你|您)?(?:收到|有)了?一条新?消息[。！!]?|(?:you have received a )?new message[.!]?",
    re.IGNORECASE,
)
NON_TEXT = re.compile(
    r"[\[【]\s*(?:草稿|语音通话|视频通话|微信红包|红包|合并转发|位置|链接|名片|文件|图片|视频|语音|"
    r"聊天记录|表情|动画表情|小程序|转账|音乐|draft|(?:voice|video|audio)(?:\s+(?:call|message))?|"
    r"location|red\s*(?:packet|envelope)|transfer|(?:contact\s*)?card|mini\s*(?:program|app)|"
    r"sticker|image|photo|file|link|emoji|chat\s*history|payment)\s*[\]】]", re.IGNORECASE
)
DRAFT = re.compile(
    r"(?:^|[:：])\s*(?:[\[({【「『]\s*(?:草稿|draft)\s*[\])}】」』]?|(?:草稿|draft)\s*[\])}】」』:：])",
    re.IGNORECASE,
)
CREDENTIAL_PATTERNS = tuple(pat for key, pat in OUTBOUND_SENSITIVE_PATTERNS
                            if key in {"bce_key", "labeled_api_key", "labeled_password", "unlock_passcode"})
CREDENTIAL = re.compile(
    r"验证码|校验码|动态(?:口令|密码|码)|一次性密码|登录码|安全码|密码\s*[:：=]|"
    r"(?<![a-z0-9_])(?:otp|passcode|verification\s+code|login\s+code|one[- ]time\s+(?:password|code))(?![a-z0-9_])"
    r"|(?<![a-z0-9_])(?:password|passwd|pwd|api[_ -]?key|(?:access[_ -]?|refresh[_ -]?|auth[_ -]?)?token|secret|pin|2fa)"
    r"(?![a-z0-9_])\s*(?:[:=]|is\b|是|为)"
    r"|(?:口令|密码|密钥|令牌)\s*(?:[:=]|是|为)"
    r"|^\s*(?:\d[ \t-]?){4,8}\s*$|https?://[^/\s]+:[^/\s]+@",
    re.IGNORECASE,
)
# These labels are common in ordinary technical discussion. Match values,
# not bare 2FA/MFA references, editor names or a model's numeric token budget.
_VALUE_LABEL = re.compile(
    r"(?<![a-z0-9_])(?:2fa|mfa|totp|auth\s+code|security\s+code|access\s+code)(?![a-z0-9_])"
    r"\s*(?:[:=]|is\b|是|为)\s*\S+"
    r"|(?<![a-z0-9_])(?!(?:max|prompt|input|output|total)_token\s*[:=]\s*\d{1,9}(?![a-z0-9_./+-]))"
    r"(?:[a-z0-9_-]+_)?(?:token|secret|api[_-]?key|access[_-]?key|private[_-]?key)(?![a-z0-9_])\s*[:=]\s*\S+"
    r"|(?:秘钥|授权码)\s*[:=是为]\s*\S+"
    r"|(?:口令码?|用码|授权码|密码|密钥|秘钥|令牌|(?<![a-z0-9_])(?:pin|mfa|2fa|totp|(?<!error )(?<!zip )code))"
    r"\s*(?:[:=是为]|is\b)?\s*(?:\d[ \t-]?){4,10}(?!\d)"
    r"|(?<!\d)(?:\d[ \t-]?){4,10}\s*(?:is\s+(?:your\s+)?|是你的)"
    r"(?:(?:access|auth|security|login|one[- ]time)\s+)?(?:code|pin|mfa|2fa|totp)\b"
    r"|^\s*\d{4,10}\s*$",
    re.IGNORECASE,
)


def credential_value(text: str) -> bool:
    return bool(_VALUE_LABEL.search(re.sub(r"[ \t]+", " ", text)))


RECALL = re.compile(
    r"撤回了?一条消息|撤回了?消息|消息已撤回|recalled a message|message was recalled", re.IGNORECASE
)
SENDER = re.compile(r"([^:：\r\n]{1,36})[:：]\s*(.+)", re.DOTALL)
PREFIXES = re.compile(r"^(?:\[(?:\d+条|有人@我)]\s*)+")
QUOTED_OR_CODE = re.compile(r"""^(?:[「『“"'>【({\[\x60]|回复|回覆|reply(?:ing)?\s+to\b)""", re.IGNORECASE)
ICONS = str.maketrans("", "", "□▢◯⊕⊗✕×≡⋮⋯▸▾◂▴⊞⊡🔔🔕📌…")
DOT_RUNS = re.compile(r"·(?:\s*·)+")
DOT_CONFUSABLES = "\u00b7\u2022\u30fb\u2027\u2219\u22c5"
STRIP_DOT_CONFUSABLES = str.maketrans("", "", DOT_CONFUSABLES)


def digest(value) -> str:
    return sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def chat_title(s: str) -> tuple[str, bool]:
    clean = unicodedata.normalize("NFKC", s).translate(ICONS)
    clean = DOT_RUNS.sub(" ", clean)
    clean = " ".join(clean.split()).strip(" ·")
    name, count = re.subn(r"\s*\(\s*\d+\s*\)$", "", clean)
    return name.strip(" ·"), bool(count)


def display(s: str) -> str:
    return chat_title(s)[0]


def _review_watch_title(title: str) -> bool:
    # A scope is a literal display spelling plus its ambient ID. Requiring
    # equality with the OCR cleanup would drop full-width punctuation. Never
    # add the cleaned string as another grant.
    if not 0 < len(title) <= 256 or not all(
        ch.isprintable() or ch in "\u200d\u3000" for ch in title
    ):
        return False
    cleaned, counted = chat_title(title)
    if not cleaned or counted or re.search(r"\s{2}|^[\s·…]|[\s·…]$|\.{3}$", title):
        return False
    # Joiners are useful inside emoji, not as invisible title content or
    # independent consent. Ignore presentation selectors for this check only.
    if not any(unicodedata.category(ch)[0] in "LNPS" for ch in cleaned):
        return False
    if "\u200d" in title:
        symbols = title.replace("\ufe0e", "").replace("\ufe0f", "")
        for i, ch in enumerate(symbols):
            if ch == "\u200d" and (
                i == 0 or i + 1 == len(symbols)
                or any(unicodedata.category(x) not in {"So", "Sk"} for x in (symbols[i - 1], symbols[i + 1]))
            ):
                return False
    return not any(ord(c) in ICONS and c not in "×…" for c in title)


def incoming_actor(name: str) -> str:
    marker = unicodedata.normalize("NFKC", name.replace("\u200c", "").replace("\u200d", ""))
    return "peer" if marker.strip().lower() in {"", "self", "peer", "我"} else name


def key(s: str) -> str:
    return "".join(display(s).split()).lower()


def restriction_key(s: str) -> str:
    # Fold middle-dot confusables ONLY for restrictions (exclusions, recalls,
    # withdrawals, tombstones, redactions, duplicate suppression), never grants.
    return key(s).translate(STRIP_DOT_CONFUSABLES)


def restriction_keys(s: str) -> set[str]:
    return {k for k in (key(s), restriction_key(s)) if k}


def sid(name: str) -> str:
    # Same local grouping key as ChatAmbientPolicy, without granting access.
    return "wx_amb_" + sha1(key(name).encode(), usedforsecurity=False).hexdigest()[:12]


def legacy_sid(name: str) -> str:
    # Historical ambient ID where embedded U+00B7 (and dot confusables) were stripped.
    fk = restriction_key(name)
    return "wx_amb_" + sha1(fk.encode(), usedforsecurity=False).hexdigest()[:12] if fk else ""


def compact_mixed(s: str) -> str:
    han = r"\u3400-\u9fff\uf900-\ufaff\U00020000-\U000323af"
    s = re.sub(rf"([{han}])\s+([a-zA-Z0-9])", r"\1\2", s)
    return re.sub(rf"([a-zA-Z0-9])\s+([{han}])", r"\1\2", s)


def normalized(s: str) -> str:
    s = unicodedata.normalize("NFKC", s).replace("\u200b", "").replace("\ufeff", "")
    s = re.sub(r"^\[(?:\d+条|有人@我|草稿)]\s*", "", s)
    return compact_mixed(" ".join(s.split())).lower()


class GuardError(ValueError):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def local_file(path: Path):
    info = path.lstat()
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or info.st_uid != os.getuid()
        or path.absolute() != path.resolve()
        or not capture_audit._local(path)
    ):
        raise GuardError("unsafe_file", "Unsafe input")
    return info


def guard_sqlite(path: Path) -> tuple:
    info = local_file(path)
    wal = Path(str(path) + "-wal")
    shm = Path(str(path) + "-shm")
    if os.path.lexists(str(path) + "-journal") or os.path.lexists(wal) != os.path.lexists(shm):
        raise GuardError("unstable_db", "Unstable database")
    if os.path.lexists(wal):
        local_file(wal)
        local_file(shm)
        return info.st_dev, info.st_ino, True
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns, False


def _probe_readable(path: Path) -> None:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    fd = os.open(path, flags)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid():
            raise GuardError("unsafe_file", "Unsafe input")
    finally:
        os.close(fd)


def strict_json(path: Path):
    def unique(pairs):
        if len(dict(pairs)) != len(pairs):
            raise GuardError("config_invalid", "Ambiguous settings")
        return dict(pairs)

    def reject_constant(_token):
        raise GuardError("config_invalid", "Malformed settings")

    local_file(path)
    raw, _ = read_regular_bytes_bounded(path, max_bytes=4 * 1024 * 1024)
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique, parse_constant=reject_constant)
    if not isinstance(data, dict):
        raise TypeError("Malformed settings")
    return data


def policy(root: Path, *, require_catchup: bool = False, require_sidebar: bool = False,
           require_recall: bool = False) -> dict:
    for leaf in ("privacy_pause.json", "privacy_pause_history.json", "inbox/chat/chat_allowlist.json"):
        if os.path.lexists(root / leaf):
            local_file(root / leaf)
    if not read_mode(root):
        raise GuardError("personal_mode_off", "Personal mode is off")
    plugins_path = root / "plugins/plugins_state.json"
    if require_catchup and not os.path.lexists(plugins_path):
        raise GuardError("plugin_disabled", "Connector paused")
    state = strict_json(plugins_path)
    enabled_map = state.get("enabled", {})
    desired_map = state.get("daemon_desired", {})
    overrides_map = state.get("privacy_overrides", {})
    if (
        not isinstance(enabled_map, dict)
        or not isinstance(desired_map, dict)
        or not isinstance(overrides_map, dict)
    ):
        raise GuardError("config_invalid", "Malformed settings")
    if (
        enabled_map.get(PLUGIN) is not True
        or desired_map.get(PLUGIN) is False
        or overrides_map.get(PLUGIN) not in (None, "shareable", "local_only")
    ):
        raise GuardError("plugin_disabled", "Connector paused")
    canonical = root / "plugin_configs" / (PLUGIN + ".json")
    if require_catchup:
        if os.path.islink(canonical.parent):
            raise GuardError("unsafe_file", "Unsafe input")
        if not os.path.lexists(canonical):
            raise GuardError("canonical_config_missing", "Catch-up requires canonical config")
        path = canonical
    else:
        path = canonical
        if not os.path.lexists(path):
            path = root / "inbox/chat/chat_allowlist.json"
    raw = strict_json(path)
    if require_catchup or require_sidebar or require_recall:
        if not validate_plugin_config(raw):
            raise GuardError("config_invalid", "Malformed settings")
        if "notification_catchup_enabled" in raw and type(raw["notification_catchup_enabled"]) is not bool:
            raise GuardError("config_invalid", "Invalid catch-up setting")
    cfg = load_plugin_config(root, migrate=False)
    if require_catchup and (
        raw.get("notification_catchup_enabled") is not True or cfg.get("notification_catchup_enabled") is not True
    ):
        raise GuardError("catchup_disabled", "Notification catch-up is disabled")
    if require_recall:
        # Workbench exposes individual watched titles even on installations
        # without the legacy "all conversations" control. Require both the
        # exact display spelling and its deterministic local session ID.
        watched = frozenset((sid(t), t) for t in raw.get("ambient_watch_titles", []) if _review_watch_title(t))
        desired = desired_map.get(PLUGIN)
        if (path != canonical or (desired is not None and desired is not True)
                or raw.get("group_recall_enabled") is not True or not cfg.get("group_recall_enabled")
                or not cfg.get("ambient_ocr_enabled")
                or not (cfg.get("ocr_capture_all_local_only") or watched)):
            raise GuardError("recall_disabled", "Group recall requires explicit owner consent")
    elif require_sidebar:
        if (not cfg.get("sidebar_previews_enabled") or raw.get("sidebar_previews_enabled") is not True
                or not cfg.get("ambient_ocr_enabled") or not cfg.get("ocr_capture_all_local_only")
                or not os.path.lexists(root / "plugin_configs" / (PLUGIN + ".json"))):
            raise ValueError("Sidebar previews disabled")
    elif (
        not cfg["ambient_notif_enabled"]
        or raw.get("ambient_notif_enabled", require_catchup) is not True
        or not cfg["notif_capture_all_local_only"]
    ):
        raise GuardError("broad_notifications_disabled", "Broad notifications have not been enabled")
    try:
        legacy = _check_im(root)
    except capture_audit._Blocked:
        try:
            until, _ = pause_windows(root, read_only=True)
        except (ValueError, TypeError, RecursionError):
            raise GuardError("config_invalid", "Invalid pause file") from None
        except OSError:
            raise GuardError("chat_unavailable", "Chat unavailable") from None
        if until > now_ms():
            raise GuardError("paused", "Paused") from None
        raise GuardError("chat_unavailable", "Chat unavailable") from None
    until, windows = pause_windows(root, read_only=True)
    if until > now_ms():
        raise GuardError("paused", "Paused")
    legacy_file = root / "inbox/chat/chat_allowlist.json"
    legacy_raw = strict_json(legacy_file) if os.path.lexists(legacy_file) else {}
    if not validate_plugin_config(legacy_raw):
        raise GuardError("config_invalid", "Invalid legacy settings")
    excluded = set()
    for group in (legacy, legacy_raw, raw):
        if require_sidebar or require_catchup or require_recall:
            if group.get("default_allowed_tier") == "redacted":
                raise GuardError("chat_unavailable", "Redacted scope")
            for label, tier in group.get("session_tiers", {}).items():
                if tier == "redacted":
                    excluded.update(restriction_keys(label))
        for name in ("ambient_exclude_titles", "exclude_sessions"):
            if not isinstance(group.get(name, []), list):
                raise TypeError("Invalid exclusions")
            for item in group.get(name, []):
                if not isinstance(item, str):
                    raise TypeError("Invalid exclusion")
                excluded.update(restriction_keys(item))
    result = {
        "bindings": cfg["session_aliases"],
        "names": cfg["session_display_names"],
        "excluded": sorted(excluded),
        "windows": windows,
        "legacy_bindings": legacy_raw.get("session_aliases", {}),
        "legacy_names": legacy_raw.get("session_display_names", {}),
        "scope": digest([raw, legacy, legacy_raw, overrides_map.get(PLUGIN)]),
    }
    if require_recall:
        channels = {"screen"}
        broad = cfg["ocr_capture_all_local_only"]
        result["watch_only"] = None if broad else watched
        result["notify_only"] = None if cfg["notif_capture_all_local_only"] else watched
        if cfg["ambient_notif_enabled"] and (cfg["notif_capture_all_local_only"] or watched):
            channels.add("notification")
            if cfg["notification_catchup_enabled"] and cfg["notif_capture_all_local_only"]:
                channels.add("catchup")
        if cfg["sidebar_previews_enabled"] and broad:
            channels.add("sidebar")
        if cfg["local_archive_dirs"]:
            channels.add("archive")
        result["channels"] = frozenset(channels)
        result["self_names"] = frozenset(source_name.strip().casefold() for source_name in cfg["self_names"])
    if require_catchup:
        result["notification_catchup_enabled"] = True
        result["config_source"] = "canonical"
    return result


@dataclass(frozen=True, repr=False)
class Notice:
    native: str
    time: int
    title: str
    body: str
    skip: str = ""


def read_notifications() -> tuple[list[Notice], Counter]:
    path = NOTIFICATIONS
    before = guard_sqlite(path)
    _probe_readable(path)
    if before[-1]:
        _probe_readable(Path(str(path) + "-wal"))
        _probe_readable(Path(str(path) + "-shm"))
    uri = path.as_uri() + ("?mode=ro" if before[-1] else "?mode=ro&immutable=1")
    counts = Counter()
    entries = []
    with closing(sqlite3.connect(uri, uri=True, timeout=2)) as db:
        db.execute("PRAGMA query_only=ON")
        db.execute("PRAGMA trusted_schema=OFF")
        db.execute("PRAGMA temp_store=MEMORY")
        db.execute("BEGIN")
        if (
            db.execute(
                "SELECT count(*) FROM sqlite_master WHERE type='table' AND name IN ('record','app')"
            ).fetchone()[0]
            != 2
        ):
            raise GuardError("source_schema", "Unexpected schema")
        # Scope in SQL before decoding. No inspection of other applications.
        for blob, when in db.execute("""
            SELECT CASE WHEN length(x.data) <= 1048576 THEN x.data END,x.delivered_date
            FROM record x JOIN app a ON a.app_id=x.app_id
            WHERE a.identifier='com.tencent.xinWeChat' COLLATE NOCASE ORDER BY x.delivered_date
        """):
            counts["scanned"] += 1
            try:
                if (
                    not isinstance(blob, bytes)
                    or not isinstance(when, (float, int))
                    or not math.isfinite(when)
                ):
                    raise ValueError
                request = plistlib.loads(blob)["req"]
                fields = [request[f] for f in ("iden", "titl", "body")]
                if any(not isinstance(s, str) or not s.strip() or "\0" in s for s in fields):
                    raise ValueError
                native, title, text = fields
                at = round((when + APPLE_EPOCH) * 1000)
                if (
                    len(text) > 32768
                    or len(title) > 256
                    or not 0 < at <= now_ms()
                    or any(ord(ch) < 32 for ch in title)
                    or any(ord(ch) < 32 and ch not in "\n\t\r" for ch in text)
                ):
                    raise ValueError
                # Suppression evidence survives even when a subtitle or an ambiguous
                # delivery identifier makes the banner unsuitable for reconstruction.
                skip = "unsupported" if request.get("subt") else ""
                entries.append(Notice(digest(native), at, title.strip(), text.strip(), skip))
            except (
                KeyError,
                TypeError,
                ValueError,
                OverflowError,
                RecursionError,
                plistlib.InvalidFileException,
                ExpatError,
            ):
                counts["unsupported"] += 1
    if guard_sqlite(path) != before:
        raise GuardError("source_replaced", "Notification database replaced")
    occurrences = Counter(x.native for x in entries)
    return [replace(x, skip="ambiguous") if occurrences[x.native] > 1 else x for x in entries], counts


def split(text: str) -> tuple[str, str]:
    text = PREFIXES.sub("", text.strip())
    if QUOTED_OR_CODE.match(text):
        return "", text
    m = SENDER.fullmatch(text)
    if m and not (m[1].lower().startswith("http") or m[1].isdigit() or m[2].startswith("//")):
        return m[1].strip(), m[2].strip()
    return "", text.strip()


def blocked(row: Notice, body: str) -> str | None:
    name = key(row.title)
    emoji = len(name) == 1 and ord(name) >= 0x1F000 and unicodedata.category(name) == "So"
    if (
        name in SYSTEM
        or (not emoji and not any(c.isalnum() for c in name))
        or name.endswith("的聊天记录")
        or name.startswith(("http://", "https://"))
        or name.isdigit()
    ):
        return "system"
    # A draft marker followed by a colon can look like a sender name.
    # Check the unsplit text as well, after normalizing any unread badge.
    raw = unicodedata.normalize("NFKC", "".join(c for c in row.body if unicodedata.category(c) != "Cf"))
    raw = PREFIXES.sub("", raw.strip())
    if DRAFT.search(raw) or NON_TEXT.search(raw):
        return "placeholder"
    clean = "".join(c for c in body if unicodedata.category(c) != "Cf").strip()
    clean = unicodedata.normalize("NFKC", clean)
    if (not clean or MASKED.fullmatch(clean) or NON_TEXT.search(clean) or DRAFT.search(clean)
            or re.fullmatch(r"(?:你|您)?有(?:一|\d+)条未读消息[。!]?", clean)):
        return "placeholder"
    all_text = unicodedata.normalize("NFKC", row.title + "\n" + row.body)
    plain = "".join(c for c in all_text if unicodedata.category(c) != "Cf")
    if (detect_secrets(plain) or CREDENTIAL.search(plain) or CREDENTIAL.fullmatch(clean) or credential_value(plain)
            or any(pattern.search(plain) for pattern in CREDENTIAL_PATTERNS)):
        return "protected"
    return None
