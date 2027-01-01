"""Local, manual input for the owner repair. No daemon or background reader."""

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
from context_hub.privacy import detect_secrets

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))
from sync_inbox import load_plugin_config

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
CREDENTIAL = re.compile(
    r"验证码|校验码|动态(?:口令|密码|码)|一次性密码|登录码|安全码|密码\s*[:：=]|"
    r"\b(?:otp|passcode|verification code|login code|one[- ]time (?:password|code)|password\s*[:=])\b"
    r"|^\s*\d{4,8}\s*$|https?://[^/\s]+:[^/\s]+@",
    re.IGNORECASE,
)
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


def local_file(path: Path):
    info = path.lstat()
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or info.st_uid != os.getuid()
        or path.absolute() != path.resolve()
        or not capture_audit._local(path)
    ):
        raise ValueError("Unsafe input")
    return info


def guard_sqlite(path: Path) -> tuple:
    info = local_file(path)
    wal = Path(str(path) + "-wal")
    shm = Path(str(path) + "-shm")
    if os.path.lexists(str(path) + "-journal") or os.path.lexists(wal) != os.path.lexists(shm):
        raise ValueError("Unstable database")
    if os.path.lexists(wal):
        local_file(wal)
        local_file(shm)
        return info.st_dev, info.st_ino, True
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns, False


def strict_json(path: Path):
    def unique(pairs):
        if len(dict(pairs)) != len(pairs):
            raise ValueError("Ambiguous settings")
        return dict(pairs)

    local_file(path)
    raw, _ = read_regular_bytes_bounded(path, max_bytes=4 * 1024 * 1024)
    data = json.loads(raw.decode("utf-8"), object_pairs_hook=unique)
    if not isinstance(data, dict):
        raise TypeError("Malformed settings")
    return data


def policy(root: Path) -> dict:
    for leaf in ("privacy_pause.json", "privacy_pause_history.json", "inbox/chat/chat_allowlist.json"):
        if os.path.lexists(root / leaf):
            local_file(root / leaf)
    if not read_mode(root):
        raise ValueError("Personal mode is off")
    try:
        legacy = _check_im(root)
    except capture_audit._Blocked:
        raise ValueError("Chat unavailable") from None
    state = strict_json(root / "plugins/plugins_state.json")
    if (
        state.get("enabled", {}).get(PLUGIN) is not True
        or state.get("daemon_desired", {}).get(PLUGIN) is False
        or state.get("privacy_overrides", {}).get(PLUGIN) not in (None, "shareable", "local_only")
    ):
        raise ValueError("Connector paused")
    path = root / "plugin_configs" / (PLUGIN + ".json")
    if not os.path.lexists(path):
        path = root / "inbox/chat/chat_allowlist.json"
    raw = strict_json(path)
    cfg = load_plugin_config(root, migrate=False)
    if (
        not cfg["ambient_notif_enabled"]
        or raw.get("ambient_notif_enabled") is not True
        or not cfg["notif_capture_all_local_only"]
    ):
        raise ValueError("Broad notifications have not been enabled")
    until, windows = pause_windows(root, read_only=True)
    if until > now_ms():
        raise ValueError("Paused")
    excluded = set()
    for group in (legacy, raw):
        for name in ("ambient_exclude_titles", "exclude_sessions"):
            if not isinstance(group.get(name, []), list):
                raise TypeError("Invalid exclusions")
            for item in group.get(name, []):
                if not isinstance(item, str):
                    raise TypeError("Invalid exclusion")
                excluded.update(restriction_keys(item))
    return {
        "bindings": cfg["session_aliases"],
        "names": cfg["session_display_names"],
        "excluded": sorted(excluded),
        "windows": windows,
        "scope": digest([raw, legacy, state.get("privacy_overrides", {}).get(PLUGIN)]),
    }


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
            raise ValueError("Unexpected schema")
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
        raise ValueError("Notification database replaced")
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
    clean = "".join(c for c in body if unicodedata.category(c) != "Cf").strip()
    if not clean or MASKED.fullmatch(clean) or clean.startswith("[草稿]"):
        return "placeholder"
    all_text = unicodedata.normalize("NFKC", row.title + "\n" + row.body)
    plain = "".join(c for c in all_text if unicodedata.category(c) != "Cf")
    if detect_secrets(plain) or CREDENTIAL.search(plain) or CREDENTIAL.fullmatch(clean):
        return "protected"
    return None
