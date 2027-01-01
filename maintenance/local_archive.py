"""Manual plugin-local import for ordinary WeChat text from user-selected archives.

Runs locally against an existing personal Raw Memory Hub using the installed Hub
Python runtime (`-IB`). Never invokes Hub's shareable chat collector, launches
subprocesses, touches the network, or logs raw paths, names, or message bodies.
Default CLI operation (`--data-dir ROOT`) is a read-only preview.
"""

from __future__ import annotations

import argparse
import csv
import datetime as dt
import hmac
import io
import json
import os
import re
import secrets
import sqlite3
import stat
import sys
import unicodedata
import zipfile
from collections import Counter, defaultdict
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path
from typing import Any

from context_collectors import chat
from context_collectors.capture_audit import _Blocked, _read_index
from context_collectors.capture_messages import _check_im
from context_collectors.runtime import default_device_id
from context_hub import replay_guards
from context_hub.capture_intervals import pause_windows
from context_hub.cloud_files import is_placeholder, safe_directory
from context_hub.models import new_ulid, now_ms
from context_hub.personal_mode import read_mode
from context_hub.privacy import (
    _CREDENTIAL_ASSIGNMENT,
    OUTBOUND_SENSITIVE_PATTERNS,
    detect_secrets,
)
from context_hub.raw_log import RawLog
from context_hub.store import HubStore

_MAINTENANCE_DIR = str(Path(__file__).resolve().parent)
_SCRIPTS_DIR = str(Path(__file__).resolve().parent.parent / "scripts")
if _MAINTENANCE_DIR not in sys.path:
    sys.path.insert(0, _MAINTENANCE_DIR)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

import notification_plan as plan
import notification_source as source
import restore_notifications as restore
from sync_inbox import parse_message_metadata, validate_plugin_config

PLUGIN = source.PLUGIN
CONNECTOR = "chat-for-agent/wechat"
MODE = "wechat_local_archive_import"
PROOF_KEY = "owner_local_archive_import"
RECEIPT_DIR_PARTS = ("plugin_state", PLUGIN, "local_archive")
RECEIPT_ID_RE = re.compile(r"^[0-9]{13}_[0-9a-f]{16}$")
PLAN_ID_RE = re.compile(r"^[0-9]{13}\.[0-9a-f]{64}$")
SESSION_ID_RE = re.compile(r"^[\w:@.-]{1,180}$")
REF_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,120}$")

MAX_ARCHIVE_DIRS = 16
MAX_SCAN_DEPTH = 2
MAX_ENTRIES_SCANNED = 5_000
MAX_FILES_PER_RUN = 200
MAX_FILE_BYTES = 20 * 1024 * 1024
MAX_TOTAL_BYTES = 100 * 1024 * 1024
MAX_EVENTS_PER_RUN = 5_000
PLAN_TTL_MS = 600_000
CROSS_CHANNEL_WINDOW_MS = 5_000

_PLAIN_MSG_TYPES = frozenset({"", "text", "1"})
_NON_PLAIN_PREFIXES = ("[语音转写]", "[分享链接]", "[分享]", "[文件]", "[位置]")
_DRAFT_PREFIX_RE = re.compile(r"^\s*(?:\[(?:草稿|draft)\]|【(?:草稿|draft)】)", re.IGNORECASE)
_NON_PLAIN_TOKEN_RE = re.compile(
    r"^\s*(?:"
    r"\[(?:图片|语音|视频|动画表情|表情|文件|语音通话|视频通话|通话|语音转写|分享链接|分享|链接|卡片|位置|定位|"
    r"红包|微信红包|转账|名片|个人名片|公众号名片|小程序|聊天记录|合并转发|视频号|音乐|收藏|拍了拍|"
    r"photo|image|img|picture|sticker|emoji|voice|audio|video|file|attachment|location|link|card|share|"
    r"voice\s*call|video\s*call|call|red\s*packet|transfer|contact(?:\s*card)?|mini\s*program|chat\s*history)\]"
    r"|【(?:图片|语音|视频|动画表情|表情|文件|语音通话|视频通话|红包|微信红包|转账|名片|小程序|位置|聊天记录|合并转发)】"
    r")(?:\s|$|[:：·\-—])",
    re.IGNORECASE,
)
_CREDENTIAL_OUTBOUND_PATTERNS = tuple(
    (tag, pat)
    for tag, pat in OUTBOUND_SENSITIVE_PATTERNS
    if tag in {"bce_key", "labeled_api_key", "labeled_password", "unlock_passcode"}
)
_URL_RE = re.compile(r"https?://[^\s<>\"'`)]+", re.IGNORECASE)

_FORBIDDEN_SUBTREES = frozenset(
    {
        "/System",
        "/Library",
        "/Applications",
        "/etc",
        "/private/etc",
        "/usr",
        "/bin",
        "/sbin",
        "/dev",
        "/proc",
        "/sys",
        "/Network",
        "/cores",
        "/opt",
        "/var/db",
        "/private/var/db",
        "/private/var/root",
        "/private/var/log",
        "/private/var/mail",
        "/private/var/run",
    }
)
_FORBIDDEN_EXACT_ROOTS = frozenset(
    {
        "/",
        "/Users",
        "/home",
        "/Volumes",
        "/tmp",
        "/var",
        "/var/folders",
        "/private",
        "/private/tmp",
        "/private/var",
        "/private/var/folders",
    }
)
_BROAD_HOME_CHILDREN = frozenset(
    {
        "desktop",
        "documents",
        "downloads",
        "library",
        "movies",
        "music",
        "pictures",
        "public",
        "applications",
        "sites",
        "dropbox",
        "google drive",
        "onedrive",
        "icloud drive",
    }
)
_SKIP_SCAN_DIRS = frozenset(
    {
        "media",
        "images",
        "image",
        "img",
        "pics",
        "pic",
        "photos",
        "photo",
        "files",
        "file",
        "attachments",
        "attachment",
        "video",
        "videos",
        "voice",
        "voices",
        "audio",
        "emoji",
        "emojis",
        "sticker",
        "stickers",
        "avatars",
        "avatar",
        "assets",
        "static",
        "thumbs",
        "thumbnails",
        "cache",
        "temp",
        "tmp",
        "logs",
        "log",
        "backup",
        "backups",
        "db",
        "database",
        "databases",
        "sqlite",
        "node_modules",
        "__pycache__",
        "venv",
        "env",
        "dist",
        "build",
        "target",
        "vendor",
        "pods",
        "library",
        "applications",
        "desktop",
        "documents",
        "downloads",
        "pictures",
        "movies",
        "music",
        "system",
    }
)
_SKIP_DIR_SUFFIXES = (
    ".app",
    ".framework",
    ".bundle",
    ".pkg",
    ".dmg",
    ".xcarchive",
    ".xcodeproj",
    ".photoslibrary",
    ".rtfd",
    ".pages",
    ".numbers",
    ".key",
)
_SKIP_META_FILENAMES = frozenset(
    set(chat._SKIP_META_FILENAMES)
    | {
        "plugins_state.json",
        "personal_mode.json",
        "privacy_pause.json",
        "privacy_pause_history.json",
        "builtin_modules.json",
        "daemon_health.json",
        "registry-entry.json",
        "package.json",
        "tsconfig.json",
    }
)
_SUMMARY_COUNT_KEYS = (
    "parsed_messages",
    "eligible",
    "existing",
    "cross_channel_existing",
    "duplicate_in_batch",
    "excluded",
    "paused",
    "withdrawn",
    "recalled",
    "redacted",
    "protected",
    "non_wechat",
    "non_text",
    "placeholder",
    "system",
    "conflict",
    "ambiguous",
    "invalid_time",
)


class LocalArchiveError(ValueError):
    """Fail-closed domain error carrying a fixed machine code and privacy-safe note."""

    def __init__(self, reason: str, note: str) -> None:
        super().__init__(note)
        self.reason = reason
        self.note = note


@dataclass(frozen=True, repr=False)
class ArchivePolicy:
    dirs: tuple[Path, ...]
    excluded: frozenset[str]
    redacted_sessions: frozenset[str]
    self_names: tuple[str, ...]
    canonical_aliases: dict[str, str]
    legacy_aliases: dict[str, str]
    display_names: dict[str, str]
    legacy_display_names: dict[str, str]
    windows: tuple[tuple[int, int], ...]
    scope: str


@dataclass(frozen=True, repr=False)
class ScannedFile:
    path: Path
    signature: tuple[int, int, int, int, int]


@dataclass(frozen=True, repr=False)
class ScanResult:
    files: tuple[ScannedFile, ...]
    skipped_unsafe_files: int
    skipped_dirs: int
    unreadable_files: int
    scan_capped: bool


@dataclass(frozen=True, repr=False)
class RawFileAudit:
    non_wechat_indices: frozenset[int]
    non_text_indices: frozenset[int]
    raw_suppressed: dict[str, str]


@dataclass(frozen=True, repr=False)
class Candidate:
    source_id: str
    session_id: str
    session_name: str
    platform_id: str | None
    is_group: bool
    actor: str
    self_sent: bool
    t_start: int
    normalized_text: str
    observation: tuple[str, int, str, str, str]
    event: dict[str, Any]
    file_index: int


@dataclass(frozen=True, repr=False)
class ExistingRow:
    event_id: str
    at: int
    session_id: str
    session_name: str
    text: str
    actor: str
    self_sent: bool
    is_group: bool
    deleted: bool
    redacted: bool
    recalled: bool
    kind: str
    connector: str
    source_id: str


def _path_parts_key(path: Path) -> tuple[str, ...]:
    parts = path.parts
    return tuple(p.casefold() for p in parts) if sys.platform == "darwin" else parts


def _paths_overlap(a: Path, b: Path) -> bool:
    ap = _path_parts_key(a)
    bp = _path_parts_key(b)
    if ap == bp:
        return True
    if len(ap) < len(bp) and bp[: len(ap)] == ap:
        return True
    if len(bp) < len(ap) and ap[: len(bp)] == bp:
        return True
    try:
        return os.path.samestat(a.lstat(), b.lstat())
    except OSError:
        return False


def _is_relative_key(path: Path, base: Path) -> bool:
    pp = _path_parts_key(path)
    bp = _path_parts_key(base)
    return len(pp) >= len(bp) and pp[: len(bp)] == bp


def _check_safe_root(data_dir: Path | str) -> Path:
    raw = str(data_dir)
    if not raw or "\x00" in raw or any(ord(ch) < 32 for ch in raw):
        raise LocalArchiveError("invalid_data_dir", "Invalid data directory.")
    root = Path(raw)
    if not root.is_absolute():
        raise LocalArchiveError("invalid_data_dir", "An absolute data directory is required.")
    try:
        st = root.lstat()
        resolved = root.resolve(strict=True)
    except OSError:
        raise LocalArchiveError("invalid_data_dir", "Data directory is unavailable.") from None
    if (
        not stat.S_ISDIR(st.st_mode)
        or st.st_uid != os.getuid()
        or is_placeholder(root, st)
        or resolved != root.absolute()
        or not safe_directory(root)
    ):
        raise LocalArchiveError("invalid_data_dir", "Unsafe data directory.")
    return root


def _assert_safe_owned_dir(path: Path) -> os.stat_result:
    try:
        st = path.lstat()
    except OSError:
        raise LocalArchiveError("unsafe_archive_dir", "Selected directory is unavailable.") from None
    if (
        stat.S_ISLNK(st.st_mode)
        or not stat.S_ISDIR(st.st_mode)
        or st.st_uid != os.getuid()
        or (st.st_mode & stat.S_IWOTH)
        or is_placeholder(path, st)
        or path.resolve() != path.absolute()
        or not safe_directory(path)
    ):
        raise LocalArchiveError("unsafe_archive_dir", "Selected directory is not safe.")
    flags = (
        os.O_RDONLY
        | getattr(os, "O_DIRECTORY", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    try:
        fd = os.open(path, flags)
    except OSError:
        raise LocalArchiveError("unsafe_archive_dir", "Selected directory cannot be opened.") from None
    try:
        fst = os.fstat(fd)
        if not stat.S_ISDIR(fst.st_mode) or not os.path.samestat(st, fst):
            raise LocalArchiveError("unsafe_archive_dir", "Selected directory changed.")
        return fst
    finally:
        os.close(fd)


def _is_broad_or_unsafe_root(path: Path) -> bool:
    if any(_is_relative_key(path, Path(p)) for p in _FORBIDDEN_SUBTREES):
        return True
    p_key = _path_parts_key(path)
    if any(p_key == _path_parts_key(Path(p)) for p in _FORBIDDEN_EXACT_ROOTS):
        return True
    # Reject shallow volume roots (/Volumes/<disk>) and system temp containers (/private/var/folders/xx/yy/T)
    if _is_relative_key(path, Path("/Volumes")) and len(path.parts) <= 3:
        return True
    if _is_relative_key(path, Path("/private/var/folders")) and len(path.parts) <= 7:
        return True
    if _is_relative_key(path, Path("/var/folders")) and len(path.parts) <= 6:
        return True
    home_candidates: list[Path] = []
    try:
        h_abs = Path.home().absolute()
        home_candidates.append(h_abs)
        h_res = h_abs.resolve()
        if h_res != h_abs:
            home_candidates.append(h_res)
    except RuntimeError:
        pass
    for home in home_candidates:
        if p_key == _path_parts_key(home):
            return True
        if _is_relative_key(path, home):
            rel = path.parts[len(home.parts) :]
            if not rel:
                return True
            first = rel[0].casefold()
            if first == "library" or rel[0].startswith("."):
                return True
            if len(rel) == 1 and first in _BROAD_HOME_CHILDREN:
                return True
    return False


def _parse_absolute_dir_string(raw: Any) -> Path:
    if not isinstance(raw, str) or not raw or "\x00" in raw or any(ord(ch) < 32 for ch in raw):
        raise LocalArchiveError("invalid_archive_dirs", "Invalid local_archive_dirs entry.")
    if raw != raw.strip() or raw.startswith("~") or not raw.startswith("/") or "//" in raw:
        raise LocalArchiveError("invalid_archive_dirs", "local_archive_dirs requires clean absolute paths.")
    cleaned = raw.rstrip("/") if len(raw) > 1 else raw
    if cleaned == "/":
        raise LocalArchiveError("unsafe_archive_dir", "Broad root path is forbidden.")
    segments = cleaned.split("/")[1:]
    if not segments or any(seg in {"", ".", ".."} for seg in segments):
        raise LocalArchiveError("invalid_archive_dirs", "Path traversal segments are forbidden.")
    return Path(cleaned)


def _forbidden_watch_roots(root: Path, *configs: dict[str, Any]) -> list[Path]:
    forbidden: list[Path] = []
    for base in (root, chat.default_chat_inbox_dir(root)):
        forbidden.append(base)
        try:
            resolved_base = base.resolve(strict=False)
            if resolved_base != base:
                forbidden.append(resolved_base)
        except (OSError, RuntimeError):
            pass
    for cfg in configs:
        for entry in cfg.get("watch_dirs") or []:
            if not isinstance(entry, str) or not entry.strip():
                continue
            expanded = Path(os.path.expanduser(entry.strip()))
            norm = Path(os.path.normpath(str(expanded)))
            if norm.is_absolute():
                forbidden.append(norm)
            for candidate in (expanded, norm):
                if not candidate.is_absolute():
                    continue
                try:
                    resolved = candidate.resolve(strict=False)
                    if resolved != norm:
                        forbidden.append(resolved)
                except (OSError, RuntimeError):
                    pass
    return forbidden


def _validate_archive_dirs(
    raw_dirs: Any,
    root: Path,
    *configs: dict[str, Any],
) -> tuple[Path, ...]:
    if not isinstance(raw_dirs, list) or not raw_dirs or len(raw_dirs) > MAX_ARCHIVE_DIRS:
        raise LocalArchiveError("invalid_archive_dirs", "Valid non-empty local_archive_dirs is required.")
    forbidden = _forbidden_watch_roots(root, *configs)
    validated: list[Path] = []
    for entry in raw_dirs:
        p = _parse_absolute_dir_string(entry)
        if _is_broad_or_unsafe_root(p):
            raise LocalArchiveError("unsafe_archive_dir", "Broad or system directory is forbidden.")
        _assert_safe_owned_dir(p)
        if any(_paths_overlap(p, f) for f in forbidden):
            raise LocalArchiveError(
                "overlapping_archive_dirs",
                "local_archive_dirs must be separate from Hub data and watch directories.",
            )
        if any(_paths_overlap(p, other) for other in validated):
            raise LocalArchiveError(
                "overlapping_archive_dirs",
                "local_archive_dirs entries must not duplicate or overlap each other.",
            )
        validated.append(p)
    validated.sort(key=lambda item: str(item))
    return tuple(validated)


def _load_policy(root: Path) -> ArchivePolicy:
    for leaf in (
        "personal_mode.json",
        "privacy_pause.json",
        "privacy_pause_history.json",
        "builtin_modules.json",
        "inbox/chat/chat_allowlist.json",
    ):
        target = root / leaf
        if os.path.lexists(target):
            try:
                source.local_file(target)
            except (ValueError, OSError):
                raise LocalArchiveError("invalid_config", "Control file is unsafe.") from None
    try:
        if not read_mode(root):
            raise LocalArchiveError("personal_mode_off", "Owner personal mode is required.")
    except LocalArchiveError:
        raise
    except (ValueError, OSError):
        raise LocalArchiveError("invalid_config", "Personal mode setting is unreadable.") from None

    try:
        legacy = _check_im(root)
    except (_Blocked, ValueError, OSError):
        raise LocalArchiveError("chat_unavailable", "Chat controls are unavailable or paused.") from None

    legacy_file = root / "inbox" / "chat" / "chat_allowlist.json"
    if os.path.lexists(legacy_file):
        try:
            legacy_raw = source.strict_json(legacy_file)
        except (ValueError, TypeError, OSError):
            raise LocalArchiveError("invalid_config", "Legacy chat configuration is unreadable.") from None
        if not validate_plugin_config(legacy_raw):
            raise LocalArchiveError("invalid_config", "Legacy chat configuration is invalid.")
    else:
        legacy_raw = {}

    plugins_dir = root / "plugins"
    plugins_state_path = plugins_dir / "plugins_state.json"
    if not safe_directory(plugins_dir) or not os.path.lexists(plugins_state_path):
        raise LocalArchiveError("plugin_disabled", "Plugin state is unavailable.")
    try:
        state = source.strict_json(plugins_state_path)
    except (ValueError, TypeError, OSError):
        raise LocalArchiveError("invalid_config", "Plugin state is unreadable.") from None
    enabled_map = state.get("enabled")
    overrides_map = state.get("privacy_overrides") if "privacy_overrides" in state else {}
    if not isinstance(enabled_map, dict) or not isinstance(overrides_map, dict):
        raise LocalArchiveError("invalid_config", "Plugin state is malformed.")
    if enabled_map.get(PLUGIN) is not True:
        raise LocalArchiveError("plugin_disabled", "Connector plugin is disabled.")
    if overrides_map.get(PLUGIN) not in (None, "shareable", "local_only"):
        raise LocalArchiveError("plugin_disabled", "Connector privacy state blocks capture.")

    cfg_dir = root / "plugin_configs"
    cfg_path = cfg_dir / f"{PLUGIN}.json"
    if not safe_directory(cfg_dir) or not os.path.lexists(cfg_path):
        raise LocalArchiveError("invalid_config", "Canonical plugin configuration is required.")
    try:
        raw = source.strict_json(cfg_path)
    except (ValueError, TypeError, OSError):
        raise LocalArchiveError("invalid_config", "Canonical plugin configuration is unreadable.") from None
    if not validate_plugin_config(raw):
        raise LocalArchiveError("invalid_config", "Canonical plugin configuration is invalid.")

    try:
        until, windows = pause_windows(root, read_only=True)
    except (ValueError, OSError):
        raise LocalArchiveError("invalid_config", "Privacy pause state is unreadable.") from None
    if until > now_ms():
        raise LocalArchiveError("paused", "Capture is currently paused.")

    dirs = _validate_archive_dirs(raw.get("local_archive_dirs"), root, raw, legacy, legacy_raw)

    excluded: set[str] = set()
    redacted_sessions: set[str] = set()
    for group in (legacy, legacy_raw, raw):
        if group.get("default_allowed_tier") == "redacted":
            raise LocalArchiveError(
                "redacted_scope",
                "Default redacted scope disables unredacted local archive import.",
            )
        for field in ("ambient_exclude_titles", "exclude_sessions"):
            values = group.get(field, [])
            if not isinstance(values, list) or not all(isinstance(v, str) for v in values):
                raise LocalArchiveError("invalid_config", "Invalid exclusion configuration.")
            for item in values:
                excluded.update(source.restriction_keys(item))
        tiers = group.get("session_tiers", {})
        if not isinstance(tiers, dict):
            raise LocalArchiveError("invalid_config", "Invalid session tier configuration.")
        for k, v in tiers.items():
            if not isinstance(k, str) or not isinstance(v, str):
                raise LocalArchiveError("invalid_config", "Invalid session tier entry.")
            if v == "redacted":
                redacted_sessions.update(source.restriction_keys(k))

    raw_self = raw["self_names"] if "self_names" in raw else legacy.get("self_names", [])
    self_names = tuple(sorted({s.strip() for s in raw_self if isinstance(s, str) and s.strip()}))
    canonical_aliases = {
        k.strip(): v.strip()
        for k, v in (raw.get("session_aliases") or {}).items()
        if k.strip() and v.strip()
    }
    legacy_aliases = {
        **{
            k.strip(): v.strip()
            for k, v in (legacy.get("session_aliases") or {}).items()
            if k.strip() and v.strip()
        },
        **{
            k.strip(): v.strip()
            for k, v in (legacy_raw.get("session_aliases") or {}).items()
            if k.strip() and v.strip()
        },
    }
    legacy_display_names = {
        **{
            k.strip(): v.strip()
            for k, v in (legacy.get("session_display_names") or {}).items()
            if k.strip() and v.strip()
        },
        **{
            k.strip(): v.strip()
            for k, v in (legacy_raw.get("session_display_names") or {}).items()
            if k.strip() and v.strip()
        },
    }
    display_names = {
        **legacy_display_names,
        **{
            k.strip(): v.strip()
            for k, v in (raw.get("session_display_names") or {}).items()
            if k.strip() and v.strip()
        },
    }

    scope = source.digest(
        [
            raw,
            legacy,
            legacy_raw,
            overrides_map.get(PLUGIN),
            [str(d) for d in dirs],
            windows,
        ]
    )
    return ArchivePolicy(
        dirs=dirs,
        excluded=frozenset(excluded),
        redacted_sessions=frozenset(redacted_sessions),
        self_names=self_names,
        canonical_aliases=canonical_aliases,
        legacy_aliases=legacy_aliases,
        display_names=display_names,
        legacy_display_names=legacy_display_names,
        windows=windows,
        scope=scope,
    )


def _file_signature(path: Path) -> tuple[int, int, int, int, int]:
    info = source.local_file(path)
    if info.st_mode & stat.S_IWOTH:
        raise ValueError("World-writable file")
    if info.st_size > MAX_FILE_BYTES:
        raise ValueError("Oversized file")
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _scan_archive_dirs(dirs: tuple[Path, ...]) -> ScanResult:
    candidates: list[ScannedFile] = []
    seen_inodes: set[tuple[int, int]] = set()
    skipped_unsafe_files = 0
    skipped_dirs = 0
    scan_capped = False
    entries_seen = 0
    total_bytes = 0

    for root_dir in dirs:
        stack: list[tuple[Path, int]] = [(root_dir, 0)]
        while stack and not scan_capped:
            cur_dir, depth = stack.pop()
            try:
                _assert_safe_owned_dir(cur_dir)
                with os.scandir(cur_dir) as it:
                    entries = sorted(it, key=lambda e: e.name)
            except (OSError, LocalArchiveError):
                skipped_dirs += 1
                continue

            subdirs: list[tuple[Path, int]] = []
            for entry in entries:
                entries_seen += 1
                if entries_seen > MAX_ENTRIES_SCANNED:
                    scan_capped = True
                    break
                name = entry.name
                entry_path = cur_dir / name

                if name.endswith(".icloud"):
                    skipped_unsafe_files += 1
                    continue

                if entry.is_symlink():
                    if name.startswith(".") and Path(name).suffix.casefold() not in chat._SUPPORTED_CHAT_SUFFIXES:
                        continue
                    skipped_unsafe_files += 1
                    continue

                try:
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    skipped_unsafe_files += 1
                    continue

                if is_placeholder(entry_path, st):
                    skipped_unsafe_files += 1
                    continue

                if stat.S_ISDIR(st.st_mode):
                    low = name.casefold()
                    if (
                        name.startswith(".")
                        or low in _SKIP_SCAN_DIRS
                        or low.endswith(_SKIP_DIR_SUFFIXES)
                        or depth >= MAX_SCAN_DEPTH
                        or st.st_uid != os.getuid()
                        or bool(st.st_mode & stat.S_IWOTH)
                    ):
                        skipped_dirs += 1
                        continue
                    subdirs.append((entry_path, depth + 1))
                    continue

                if name.startswith(".") or name.casefold() in _SKIP_META_FILENAMES:
                    continue

                suffix = entry_path.suffix.casefold()
                if suffix not in chat._SUPPORTED_CHAT_SUFFIXES:
                    continue

                if (
                    not stat.S_ISREG(st.st_mode)
                    or st.st_nlink != 1
                    or st.st_uid != os.getuid()
                    or bool(st.st_mode & stat.S_IWOTH)
                    or st.st_size <= 0
                    or st.st_size > MAX_FILE_BYTES
                ):
                    skipped_unsafe_files += 1
                    continue

                try:
                    if entry_path.absolute() != entry_path.resolve():
                        skipped_unsafe_files += 1
                        continue
                except OSError:
                    skipped_unsafe_files += 1
                    continue

                dev_ino = (st.st_dev, st.st_ino)
                if dev_ino in seen_inodes:
                    continue
                if len(candidates) >= MAX_FILES_PER_RUN or total_bytes + st.st_size > MAX_TOTAL_BYTES:
                    scan_capped = True
                    break
                seen_inodes.add(dev_ino)
                total_bytes += st.st_size
                candidates.append(
                    ScannedFile(
                        path=entry_path,
                        signature=(st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns),
                    )
                )
            stack.extend(reversed(subdirs))

    # Keep highest-fidelity format per (parent, stem), matching Hub's neutral deduplication.
    best_by_stem: dict[tuple[Path, str], ScannedFile] = {}
    dirs_with_structured: set[Path] = set()
    for item in candidates:
        parent = item.path.parent
        sfx = item.path.suffix.casefold()
        if sfx in {".json", ".jsonl", ".csv", ".txt", ".md"}:
            dirs_with_structured.add(parent)
        stem_key = (parent, item.path.stem.casefold())
        prev = best_by_stem.get(stem_key)
        if prev is None or chat._FORMAT_PRIORITY.get(sfx, 99) < chat._FORMAT_PRIORITY.get(
            prev.path.suffix.casefold(), 99
        ):
            best_by_stem[stem_key] = item

    files = [
        item
        for item in best_by_stem.values()
        if not (
            item.path.name.casefold() in {"index.html", "index.htm"}
            and item.path.parent in dirs_with_structured
        )
    ]
    files.sort(key=lambda item: str(item.path))
    return ScanResult(
        files=tuple(files),
        skipped_unsafe_files=skipped_unsafe_files,
        skipped_dirs=skipped_dirs,
        unreadable_files=0,
        scan_capped=scan_capped,
    )


def _read_verified_file_bytes(item: ScannedFile) -> bytes:
    flags = (
        os.O_RDONLY
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NONBLOCK", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    fd = os.open(item.path, flags)
    try:
        st = os.fstat(fd)
        sig = (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)
        if (
            not stat.S_ISREG(st.st_mode)
            or st.st_nlink != 1
            or st.st_uid != os.getuid()
            or bool(st.st_mode & stat.S_IWOTH)
            or st.st_size > MAX_FILE_BYTES
            or is_placeholder(item.path, st)
            or sig != item.signature
        ):
            raise LocalArchiveError("state_changed", "Archive file changed during read.")
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            data = fh.read(MAX_FILE_BYTES + 1)
            after = os.fstat(fh.fileno())
            if (after.st_dev, after.st_ino, after.st_size, after.st_mtime_ns, after.st_ctime_ns) != item.signature:
                raise LocalArchiveError("state_changed", "Archive file changed during read.")
    finally:
        if fd >= 0:
            os.close(fd)
    if len(data) > MAX_FILE_BYTES:
        raise LocalArchiveError("state_changed", "Archive file exceeded size limit.")
    return data


def _raw_source_id(sid: str, pid: str) -> str | None:
    clean_sid = chat._clean_chat_label(str(sid or ""))
    clean_pid = str(pid or "").strip()
    if clean_sid and clean_pid:
        return f"wechat:{clean_sid}:{clean_pid}"
    return None


def _classify_raw_suppression(msg_type: str, text: str, *, explicit_non_text: bool = False) -> str | None:
    if explicit_non_text or (msg_type and msg_type.strip().casefold() not in _PLAIN_MSG_TYPES):
        return "non_text"
    if not text:
        return None
    if source.RECALL.search(text) or parse_message_metadata(text).get("recalled"):
        return "recalled"
    clean = "".join(c for c in text if unicodedata.category(c) != "Cf").strip()
    if not clean or source.MASKED.fullmatch(clean) or _DRAFT_PREFIX_RE.match(clean):
        return "placeholder"
    if text.startswith(_NON_PLAIN_PREFIXES) or _NON_PLAIN_TOKEN_RE.match(clean):
        return "non_text"
    if _contains_credentials(text):
        return "protected"
    return None


def _different_platform(row: dict) -> bool:
    return "platform" in row and str(row["platform"]).strip().casefold() != "wechat"


def _inspect_raw_export(raw_bytes: bytes, filename: str) -> RawFileAudit:
    """Audit raw non-ZIP export bytes for platform declarations, non-text types, and suppressed IDs.

    Closes Hub chat.py gaps without duplicating archive parsing:
    - Flat CSV / generic JSONL / JSON-list platform values != 'wechat'
    - Mixed standard+generic JSONL where an unverified line lacks `platform`
    - CSV `type` column and `wechat-archive-delta/v1` `local_type != 1`
    - Same-serverId recalls/media/placeholders/credentials dropped silently by chat.py
    """
    suffix = Path(filename).suffix.casefold()
    stem = Path(filename).stem
    non_wechat_indices: set[int] = set()
    non_text_indices: set[int] = set()
    raw_suppressed: dict[str, str] = {}

    if suffix == ".csv":
        text = chat._decode_chat_bytes(raw_bytes)
        for idx, row in enumerate(csv.DictReader(io.StringIO(text), strict=True), 1):
            plat = str(row.get("platform") or "").strip().casefold()
            if plat != "wechat":
                non_wechat_indices.add(idx)
                continue
            raw_type = str(
                row.get("type") or row.get("msg_type") or row.get("msgType") or row.get("类型") or ""
            ).strip().casefold()
            is_non_text = bool(raw_type and raw_type not in _PLAIN_MSG_TYPES)
            if is_non_text:
                non_text_indices.add(idx)
            pid = str(
                row.get("serverId") or row.get("server_id") or row.get("msgSvrId") or row.get("id") or ""
            ).strip()
            sid = str(row.get("session_id") or row.get("session") or row.get("会话ID") or stem).strip()
            msg_text = str(
                row.get("content")
                or row.get("text")
                or row.get("message")
                or row.get("内容")
                or row.get("消息内容")
                or ""
            )
            reason = _classify_raw_suppression(raw_type, msg_text, explicit_non_text=is_non_text)
            if reason and (source_id := _raw_source_id(sid, pid)):
                raw_suppressed[source_id] = reason
        return RawFileAudit(
            non_wechat_indices=frozenset(non_wechat_indices),
            non_text_indices=frozenset(non_text_indices),
            raw_suppressed=raw_suppressed,
        )

    if suffix == ".jsonl":
        text = chat._decode_chat_bytes(raw_bytes)
        parsed_lines: list[tuple[int, dict[str, Any]]] = []
        header_meta: dict[str, Any] | None = None
        for idx, line in enumerate(text.splitlines(), 1):
            stripped = line.strip()
            if not stripped:
                continue
            obj = json.loads(stripped)
            if not isinstance(obj, dict):
                continue
            parsed_lines.append((idx, obj))
            if obj.get("_type") == "header" and isinstance(obj.get("meta"), dict):
                header_meta = obj["meta"]

        header_is_wechat = bool(
            header_meta is not None
            and str(header_meta.get("platform") or "").strip().casefold() == "wechat"
        )
        header_sid = (
            str(
                header_meta.get("groupId")
                or header_meta.get("sessionId")
                or header_meta.get("id")
                or header_meta.get("name")
                or stem
            ).strip()
            if header_meta is not None
            else stem
        )

        message_index = 0
        for idx, obj in parsed_lines:
            otype = obj.get("_type")
            if otype in {"header", "member"}:
                continue
            if otype == "message" and header_meta is not None:
                # Standard records count messages only. A per-row platform
                # conflict cannot inherit the enclosing room's platform.
                message_index += 1
                if not header_is_wechat or _different_platform(obj):
                    non_wechat_indices.add(message_index)
                    continue
                mtype = obj.get("type")
                if mtype is not None and str(mtype).strip().casefold() not in _PLAIN_MSG_TYPES:
                    non_text_indices.add(message_index)
                pid = str(
                    obj.get("serverId") or obj.get("msgSvrId") or obj.get("platformMessageId") or obj.get("id") or ""
                ).strip()
                raw_text = str(obj.get("content") or obj.get("text") or "")
                if mtype in {99, "recall"}:
                    reason = "recalled"
                elif mtype in {5, 80, "system", "sticker"} or (
                    mtype is not None and str(mtype).strip().casefold() not in _PLAIN_MSG_TYPES
                ):
                    reason = "non_text"
                else:
                    reason = _classify_raw_suppression(str(mtype or ""), raw_text)
                if reason and (source_id := _raw_source_id(header_sid, pid)):
                    raw_suppressed[source_id] = reason
                continue

            schema = obj.get("schema")
            if schema == "chat-archive-delta/v1":
                non_wechat_indices.add(idx)
                continue
            if schema == "wechat-archive-delta/v1":
                if obj.get("op") != "upsert" or not isinstance(obj.get("payload"), dict):
                    continue
                pl = obj["payload"]
                ltype = int(pl.get("local_type") or 1) & 0xFFFFFFFF
                sess_u = str(pl.get("session_username") or stem).strip()
                pid = str(pl.get("server_id") or obj.get("uid") or "").strip()
                raw_mc = pl.get("message_content")
                if isinstance(raw_mc, dict):
                    mc_text = str(raw_mc.get("value") or "") if raw_mc.get("encoding") == "utf-8" else ""
                    bad_enc = raw_mc.get("encoding") != "utf-8"
                else:
                    mc_text = str(raw_mc or "")
                    bad_enc = False
                is_non_text = ltype != 1 or bad_enc
                if is_non_text:
                    non_text_indices.add(idx)
                reason = _classify_raw_suppression("", mc_text, explicit_non_text=is_non_text)
                if reason and (source_id := _raw_source_id(sess_u, pid)):
                    raw_suppressed[source_id] = reason
                continue

            # Generic JSONL record
            plat = str(obj.get("platform") or "").strip().casefold()
            if plat != "wechat":
                non_wechat_indices.add(idx)
                continue
            raw_type = str(obj.get("type") or obj.get("msgType") or "").strip().casefold()
            is_non_text = bool(raw_type and raw_type not in _PLAIN_MSG_TYPES)
            if is_non_text:
                non_text_indices.add(idx)
            pid = str(
                obj.get("serverId")
                or obj.get("server_id")
                or obj.get("msgSvrId")
                or obj.get("platformMessageId")
                or obj.get("id")
                or ""
            ).strip()
            sid = str(obj.get("sessionId") or obj.get("session_id") or stem).strip()
            raw_text = str(obj.get("content") or obj.get("text") or "")
            reason = _classify_raw_suppression(raw_type, raw_text, explicit_non_text=is_non_text)
            if reason and (source_id := _raw_source_id(sid, pid)):
                raw_suppressed[source_id] = reason

        return RawFileAudit(
            non_wechat_indices=frozenset(non_wechat_indices),
            non_text_indices=frozenset(non_text_indices),
            raw_suppressed=raw_suppressed,
        )

    if suffix == ".json":
        text = chat._decode_chat_bytes(raw_bytes)
        payload = json.loads(text)
        if isinstance(payload, list):
            for idx, msg in enumerate(payload, 1):
                if not isinstance(msg, dict):
                    continue
                plat = str(msg.get("platform") or "").strip().casefold()
                if plat != "wechat":
                    non_wechat_indices.add(idx)
                    continue
                raw_type = str(msg.get("type") or msg.get("msgType") or "").strip().casefold()
                is_non_text = bool(raw_type and raw_type not in _PLAIN_MSG_TYPES)
                if is_non_text:
                    non_text_indices.add(idx)
                pid = str(msg.get("serverId") or msg.get("msgSvrId") or msg.get("id") or "").strip()
                sid = str(msg.get("sessionId") or msg.get("session_id") or stem).strip()
                raw_text = str(msg.get("content") or msg.get("text") or "")
                reason = _classify_raw_suppression(raw_type, raw_text, explicit_non_text=is_non_text)
                if reason and (source_id := _raw_source_id(sid, pid)):
                    raw_suppressed[source_id] = reason
        elif isinstance(payload, dict) and isinstance(payload.get("messages"), list):
            for idx, msg in enumerate(payload["messages"], 1):
                if isinstance(msg, dict) and (_different_platform(msg) or _different_platform(payload)):
                    non_wechat_indices.add(idx)
            if isinstance(payload.get("chatlab"), dict) or (
                isinstance(payload.get("meta"), dict) and isinstance(payload.get("members"), list)
            ):
                meta = payload.get("meta") if isinstance(payload.get("meta"), dict) else {}
                if str(meta.get("platform") or "").strip().casefold() == "wechat":
                    sid = str(
                        meta.get("groupId") or meta.get("sessionId") or meta.get("id") or meta.get("name") or stem
                    ).strip()
                    for idx, msg in enumerate(payload["messages"], 1):
                        if not isinstance(msg, dict) or idx in non_wechat_indices:
                            continue
                        mtype = msg.get("type")
                        if mtype is not None and str(mtype).strip().casefold() not in _PLAIN_MSG_TYPES:
                            non_text_indices.add(idx)
                        pid = str(
                            msg.get("serverId")
                            or msg.get("msgSvrId")
                            or msg.get("platformMessageId")
                            or msg.get("id")
                            or ""
                        ).strip()
                        raw_text = str(msg.get("content") or msg.get("text") or "")
                        if mtype in {99, "recall"}:
                            reason = "recalled"
                        elif mtype in {5, 80, "system", "sticker"} or (
                            mtype is not None and str(mtype).strip().casefold() not in _PLAIN_MSG_TYPES
                        ):
                            reason = "non_text"
                        else:
                            reason = _classify_raw_suppression(str(mtype or ""), raw_text)
                        if reason and (source_id := _raw_source_id(sid, pid)):
                            raw_suppressed[source_id] = reason
            elif isinstance(payload.get("session"), dict):
                sess = payload["session"]
                explicit_plat = str(payload.get("platform") or sess.get("platform") or "").strip().casefold()
                sid = str(sess.get("accountId") or sess.get("wxid") or sess.get("id") or stem).strip()
                is_wx = explicit_plat == "wechat" or (
                    not explicit_plat and (bool(sess.get("wxid")) or sid.endswith("@chatroom"))
                )
                if is_wx:
                    for msg in payload["messages"]:
                        if not isinstance(msg, dict):
                            continue
                        raw_type = str(msg.get("type") or msg.get("msgType") or "").strip().casefold()
                        pid = str(
                            msg.get("platformMessageId")
                            or msg.get("serverId")
                            or msg.get("server_id")
                            or msg.get("msgSvrId")
                            or msg.get("svrId")
                            or msg.get("msgId")
                            or msg.get("id")
                            or ""
                        ).strip()
                        raw_text = str(msg.get("content") or msg.get("text") or "")
                        reason = _classify_raw_suppression(raw_type, raw_text)
                        if reason and (source_id := _raw_source_id(sid, pid)):
                            raw_suppressed[source_id] = reason
            elif str(payload.get("platform") or "").strip().casefold() == "wechat":
                sid = str(payload.get("id") or stem).strip()
                for msg in payload["messages"]:
                    if not isinstance(msg, dict):
                        continue
                    raw_type = str(msg.get("type") or "").strip().casefold()
                    pid = str(msg.get("id") or "").strip()
                    raw_text = chat._flatten_rich_text_segments(msg.get("text"))
                    is_non_text = raw_type == "service" or bool(
                        raw_type and raw_type not in {"message", *_PLAIN_MSG_TYPES}
                    )
                    reason = _classify_raw_suppression("", raw_text, explicit_non_text=is_non_text)
                    if reason and (source_id := _raw_source_id(sid, pid)):
                        raw_suppressed[source_id] = reason

    return RawFileAudit(
        non_wechat_indices=frozenset(non_wechat_indices),
        non_text_indices=frozenset(non_text_indices),
        raw_suppressed=raw_suppressed,
    )


def _split_mixed_jsonl_bytes(raw_bytes: bytes) -> list[bytes]:
    """Keep one scope per header and one separate stream of self-described rows.

    The Hub parser otherwise applies the last header to all ChatLab messages.
    A single segment is returned unchanged, preserving its original batch digest.
    """
    rooms: list[list[str]] = []
    other: list[str] = []
    for line in chat._decode_chat_bytes(raw_bytes).splitlines():
        stripped = line.strip()
        if not stripped:
            continue
        obj = json.loads(stripped)
        if not isinstance(obj, dict):
            raise TypeError("Expected a chat object on every JSONL line")
        kind = obj.get("_type")
        if kind == "header":
            if not isinstance(obj.get("meta"), dict):
                raise ValueError("Invalid chat header")
            rooms.append([stripped])
        elif rooms and kind in ("message", "member"):
            rooms[-1].append(stripped)
        else:
            other.append(stripped)
    if not rooms or (len(rooms) == 1 and not other):
        return [raw_bytes]
    if other:
        rooms.append(other)
    return [("\n".join(group) + "\n").encode() for group in rooms]


def _parse_single_export_segments(
    raw_bytes: bytes,
    filename: str,
    parser_allowlist: dict[str, Any],
    *,
    file_path: Path | None = None,
) -> list[tuple[list[Any], RawFileAudit]]:
    if Path(filename).suffix.casefold() == ".jsonl":
        chunks = _split_mixed_jsonl_bytes(raw_bytes)
        if len(chunks) > 1:
            out: list[tuple[list[Any], RawFileAudit]] = []
            for chunk in chunks:
                audit = _inspect_raw_export(chunk, filename)
                events = chat._parse_chat_bytes(
                    chunk,
                    filename=filename,
                    allowlist=parser_allowlist,
                    require_complete=True,
                    manual_import=True,
                )
                out.append((events, audit))
            return out
    audit = _inspect_raw_export(raw_bytes, filename)
    if file_path is not None:
        events = chat.parse_chat_export_file(
            file_path,
            allowlist=parser_allowlist,
            require_complete=True,
            manual_import=True,
        )
    else:
        events = chat._parse_chat_bytes(
            raw_bytes,
            filename=filename,
            allowlist=parser_allowlist,
            require_complete=True,
            manual_import=True,
        )
    return [(events, audit)]


def _parse_file_segments(
    item: ScannedFile,
    raw_bytes: bytes,
    parser_allowlist: dict[str, Any],
) -> list[tuple[list[Any], RawFileAudit]]:
    """Parse one verified export file into `(events, audit)` segments.

    ZIP members are audited and parsed individually so duplicate basenames in
    different archive subdirectories (e.g. `telegram/chat.csv` vs `wechat/chat.csv`)
    never collide.
    """
    if item.path.suffix.casefold() != ".zip":
        return _parse_single_export_segments(
            raw_bytes,
            item.path.name,
            parser_allowlist,
            file_path=item.path,
        )

    segments: list[tuple[list[Any], RawFileAudit]] = []
    with zipfile.ZipFile(io.BytesIO(raw_bytes)) as zf:
        count = 0
        total_decompressed = 0
        for info in zf.infolist():
            if info.is_dir():
                continue
            inner_name = info.filename
            if inner_name.startswith(("/", "\\")) or ".." in Path(inner_name).parts:
                continue
            base = Path(inner_name).name
            if base.startswith(".") or "__MACOSX" in Path(inner_name).parts:
                continue
            if base.casefold() in chat._SKIP_META_FILENAMES:
                continue
            inner_sfx = Path(inner_name).suffix.casefold()
            if inner_sfx not in chat._SUPPORTED_CHAT_SUFFIXES - {".zip"}:
                continue
            remaining = chat._MAX_ZIP_TOTAL_BYTES - total_decompressed
            if remaining <= 0:
                raise ValueError("Chat archive exceeds the total size limit")
            cap = min(chat._MAX_ZIP_MEMBER_BYTES, remaining)
            if info.file_size > cap:
                raise ValueError("Chat archive member exceeds the size limit")
            count += 1
            if count > chat._MAX_ZIP_FILES:
                raise ValueError("Too many chat archive members")
            member_bytes = chat._read_zip_member_bounded(zf, info, cap)
            if member_bytes is None:
                raise ValueError("Unavailable chat archive member")
            total_decompressed += len(member_bytes)
            segments.extend(_parse_single_export_segments(member_bytes, base, parser_allowlist))
    return segments


def _is_explicit_wechat(event: Any, audit: RawFileAudit) -> bool:
    ctx = event.context if isinstance(event.context, dict) else {}
    prov = event.provenance
    locator = str(prov.locator or "")
    if (
        event.source != "wechat"
        or ctx.get("platform") != "wechat"
        or ctx.get("platform_declared") is False
        or prov.connector != CONNECTOR
        or not locator.startswith("wechat://")
    ):
        return False
    rec_idx = ctx.get("record_index")
    return not (isinstance(rec_idx, int) and rec_idx in audit.non_wechat_indices)


def _is_raw_non_text(event: Any, audit: RawFileAudit) -> bool:
    ctx = event.context if isinstance(event.context, dict) else {}
    rec_idx = ctx.get("record_index")
    return isinstance(rec_idx, int) and rec_idx in audit.non_text_indices


def _contains_credentials(*fields: str) -> bool:
    parts = []
    for value in fields:
        if not value:
            continue
        norm = unicodedata.normalize("NFKC", value)
        plain = "".join(c for c in norm if unicodedata.category(c) != "Cf")
        if plain:
            parts.append(plain)
    if not parts:
        return False
    combined = "\n".join(parts)
    if detect_secrets(combined) or source.CREDENTIAL.search(combined) or any(source.credential_value(t) for t in parts):
        return True
    if any(pat.search(combined) for _, pat in _CREDENTIAL_OUTBOUND_PATTERNS):
        return True
    for text in parts:
        if source.CREDENTIAL.fullmatch(text.strip()):
            return True
        for match in _URL_RE.finditer(text):
            if _CREDENTIAL_ASSIGNMENT.search(match.group(0)):
                return True
    return False


def _alias_target_for(key: str, policy: ArchivePolicy) -> set[str]:
    targets: set[str] = set()
    for alias_map in (policy.canonical_aliases, policy.legacy_aliases):
        if key in alias_map:
            route = plan.path_to_session(key, alias_map)
            if route:
                targets.add(route[-1])
    return targets


def _session_targets(
    raw_sid: str,
    raw_name: str,
    policy: ArchivePolicy,
) -> tuple[bool, set[str], set[str], str]:
    """Return `(ok, canonical_session_ids, restriction_targets, display_name)`.

    A real non-ambient WeChat `session_id` (not `wx_amb_*`) never follows an ambient
    title-hash alias (`wx_amb_* -> other_wxid`), preventing a merged ambient contact
    from hijacking a distinct contact that happens to share the same display name.
    """
    if not raw_sid or not SESSION_ID_RE.fullmatch(raw_sid):
        return False, set(), set(), ""
    disp = source.display(raw_name) or raw_name
    legacy_disp = " ".join(disp.translate(source.STRIP_DOT_CONFUSABLES).split())
    is_ambient_sid = raw_sid.startswith("wx_amb_")

    if is_ambient_sid:
        alias_lookup_keys = {
            raw_sid,
            raw_name,
            disp,
            source.key(disp),
            source.compact_mixed(disp),
            source.sid(disp),
            source.legacy_sid(raw_name),
            source.restriction_key(raw_name),
            source.compact_mixed(legacy_disp),
            legacy_disp,
        }
    else:
        alias_lookup_keys = {raw_sid}
    alias_lookup_keys.discard("")

    canon_targets: set[str] = set()
    legacy_targets: set[str] = set()
    all_hops: set[str] = {raw_sid, raw_name, disp, legacy_disp}
    all_hops.discard("")

    for alias_map, target_set in (
        (policy.canonical_aliases, canon_targets),
        (policy.legacy_aliases, legacy_targets),
    ):
        for k in alias_lookup_keys:
            if k in alias_map:
                route = plan.path_to_session(k, alias_map)
                if not route:
                    return False, set(), set(), ""
                all_hops.update(route)
                target_set.add(route[-1])

    if len(canon_targets) > 1 or len(legacy_targets) > 1:
        return False, set(), set(), ""
    if canon_targets and legacy_targets and canon_targets != legacy_targets:
        return False, set(), set(), ""

    resolved_sid = next(iter(canon_targets or legacy_targets), raw_sid)
    if not SESSION_ID_RE.fullmatch(resolved_sid):
        return False, set(), set(), ""

    final_name = policy.display_names.get(resolved_sid) or policy.display_names.get(raw_sid) or raw_name
    all_hops.add(final_name)

    # Equivalence set of session IDs (for cross-channel and recall/withdrawal lookup).
    # Reverse aliases attach ONLY when explicitly targeting this exact session.
    session_ids = {raw_sid, resolved_sid}
    for alias_map in (policy.canonical_aliases, policy.legacy_aliases):
        for k in alias_map:
            route = plan.path_to_session(k, alias_map)
            if route and route[-1] in session_ids:
                session_ids.add(k)

    # Preserve both canonical and legacy display names for this session (and its
    # aliased hops) in restriction targets so renaming a session in canonical config
    # cannot bypass a legacy display-name exclusion or redaction rule.
    mapped_names: set[str] = set()
    for name_map in (policy.display_names, policy.legacy_display_names):
        for k in tuple(all_hops | session_ids):
            mapped = name_map.get(k)
            if mapped:
                mapped_names.add(mapped)
    all_hops.update(mapped_names)

    # Include unaliased ambient IDs in restriction targets so title-based ambient
    # exclusions still apply, while never inheriting exclusions from another wxid
    # that owns that ambient alias.
    ambient_candidates: set[str] = set()
    for label in ({disp, raw_name, final_name} | mapped_names):
        if not label:
            continue
        ambient_candidates.add(source.sid(label))
        ambient_candidates.add(source.legacy_sid(label))
    for amb in ambient_candidates:
        if not amb:
            continue
        bound = _alias_target_for(amb, policy)
        if not bound or bound.issubset(session_ids):
            all_hops.add(amb)

    restriction_set = {rk for item in all_hops for rk in source.restriction_keys(item)}
    return True, session_ids, restriction_set, final_name


_GENERIC_ACTORS = frozenset({"", "peer", "unknown"})


class ArchiveHistory:
    """Read-only index of existing WeChat rows, recalls, tombstones, and L0 records."""

    def __init__(self, root: Path, db: sqlite3.Connection, policy: ArchivePolicy, timestamps: list[int]) -> None:
        self.policy = policy
        self.by_source_id: dict[str, list[ExistingRow]] = defaultdict(list)
        self.by_session: dict[str, list[ExistingRow]] = defaultdict(list)
        self.by_folded_name: dict[str, list[ExistingRow]] = defaultdict(list)
        self.non_ambient_names: dict[str, set[str]] = defaultdict(set)
        self.known_groups: set[str] = set()
        self.session_peer_actors: dict[str, set[str]] = defaultdict(set)
        self.recalled_targets: set[tuple[str, str]] = set()
        self.recalled_source_ids: set[str] = set()
        self.deleted_source_ids: set[str] = set()
        self.redacted_source_ids: set[str] = set()
        self.overrides: dict[str, dict[str, Any]] = {}

        log = RawLog(root / "raw", create=False)
        if os.path.lexists(log.tombstones_path):
            source.local_file(log.tombstones_path)
        if os.path.lexists(log.privacy_overrides_path):
            source.local_file(log.privacy_overrides_path)
        tombstones = log.deleted_ids()
        self.overrides = log.privacy_overrides()

        # 1. Existing session_name -> non-ambient session_id map (for ambiguity detection).
        for s, name in db.execute(
            """
            SELECT DISTINCT json_extract(event_json,'$.context.session_id'),
                            json_extract(event_json,'$.context.session_name')
              FROM raw_events
             WHERE source='wechat' AND deleted=0 AND json_valid(event_json)
               AND kind IN ('message','notification_message','visible_message')
            """
        ):
            if isinstance(s, str) and s and isinstance(name, str) and name and not s.startswith("wx_amb_"):
                self.non_ambient_names[source.key(name)].add(
                    plan.canonical(s, policy.canonical_aliases)
                )

        # 2. Existing message_recall rows across all history.
        for r in db.execute(
            """
            SELECT source_id,
                   json_extract(event_json,'$.context.session_id') AS session,
                   json_extract(event_json,'$.context.recalled_source_id') AS target
              FROM raw_events
             WHERE source='wechat' AND kind='message_recall' AND json_valid(event_json)
            """
        ):
            sess = r["session"]
            target = r["target"]
            if isinstance(sess, str) and sess and isinstance(target, str) and REF_ID_RE.fullmatch(target):
                self.recalled_targets.add((sess, target))
                self.recalled_source_ids.add(f"wechat:{sess}:{target}")

        # 3. Existing WeChat records indexed by source_id and session (all ages, >90d included).
        db_deleted_ids: set[str] = set()
        for r in db.execute(
            """
            SELECT id, t_start, connector, source_id, kind, deleted, privacy_tier, body_text, actor, valid_until,
                   json_extract(event_json,'$.context.session_id') AS session,
                   json_extract(event_json,'$.context.session_name') AS name,
                   json_extract(event_json,'$.context.recalled') AS recalled,
                   json_extract(event_json,'$.context.bubble_side') AS side,
                   json_extract(event_json,'$.context.is_group') AS grouped,
                   json_extract(event_json,'$.context.message_state') AS state
              FROM raw_events
             WHERE source='wechat'
               AND kind IN ('message','notification_message','visible_message')
            """
        ):
            ov_tier = (self.overrides.get(r["id"]) or {}).get("tier")
            is_redacted = r["privacy_tier"] == "redacted" or ov_tier == "redacted"
            is_deleted = bool(r["deleted"] or r["id"] in tombstones or r["valid_until"] is not None)
            is_recalled = bool(r["recalled"] or r["state"] == "recalled")
            if is_deleted:
                db_deleted_ids.add(r["id"])
                self.deleted_source_ids.add(r["source_id"])
            if is_redacted:
                self.redacted_source_ids.add(r["source_id"])
            self._add_existing(
                ExistingRow(
                    event_id=str(r["id"] or ""),
                    at=int(r["t_start"]),
                    session_id=str(r["session"] or ""),
                    session_name=str(r["name"] or ""),
                    text=source.normalized(r["body_text"] or ""),
                    actor=str(r["actor"] or ""),
                    self_sent=(r["side"] == "self" or r["actor"] == "self"),
                    is_group=bool(r["grouped"]),
                    deleted=is_deleted,
                    redacted=is_redacted,
                    recalled=is_recalled,
                    kind=str(r["kind"]),
                    connector=str(r["connector"]),
                    source_id=str(r["source_id"]),
                )
            )

        # 4. Bounded L0 day-bucket scan ONLY for UTC dates touched by this archive batch.
        all_deleted_ids = tombstones | db_deleted_ids
        buckets: set[int] = set()
        for ts in timestamps:
            buckets.add(ts // plan.DAY)
            buckets.add(max(0, ts - CROSS_CHANNEL_WINDOW_MS) // plan.DAY)
            buckets.add((ts + CROSS_CHANNEL_WINDOW_MS) // plan.DAY)
        for bucket in sorted(buckets):
            folder = dt.datetime.fromtimestamp(bucket * 86400, dt.UTC).strftime("%Y/%m/%d")
            path = log.root / folder / "wechat.jsonl"
            if not path.exists() and not path.is_symlink():
                continue
            source.local_file(path)
            for entry in log._records(path):
                if entry.get("source") != "wechat":
                    continue
                kind = entry.get("kind")
                ctx = entry.get("context") or {}
                prov = entry.get("provenance") or {}
                if kind == "message_recall":
                    sess = ctx.get("session_id")
                    target = ctx.get("recalled_source_id")
                    if isinstance(sess, str) and sess and isinstance(target, str) and REF_ID_RE.fullmatch(target):
                        self.recalled_targets.add((sess, target))
                        self.recalled_source_ids.add(f"wechat:{sess}:{target}")
                    continue
                if kind not in {"message", "notification_message", "visible_message"}:
                    continue
                eid = entry["id"]
                sid_val = str(prov.get("source_id") or "")
                ov_tier = (self.overrides.get(eid) or {}).get("tier")
                is_redacted = (entry.get("privacy") or {}).get("tier") == "redacted" or ov_tier == "redacted"
                is_deleted = eid in all_deleted_ids
                if is_deleted and sid_val:
                    self.deleted_source_ids.add(sid_val)
                if is_redacted and sid_val:
                    self.redacted_source_ids.add(sid_val)
                self._add_existing(
                    ExistingRow(
                        event_id=str(eid or ""),
                        at=int(entry["t_start"]),
                        session_id=str(ctx.get("session_id") or ""),
                        session_name=str(ctx.get("session_name") or ""),
                        text=source.normalized((entry.get("content") or {}).get("text") or ""),
                        actor=str(entry.get("actor") or ""),
                        self_sent=(ctx.get("bubble_side") == "self" or entry.get("actor") == "self"),
                        is_group=bool(ctx.get("is_group")),
                        deleted=is_deleted,
                        redacted=is_redacted,
                        recalled=bool(ctx.get("recalled") or ctx.get("message_state") == "recalled"),
                        kind=str(kind),
                        connector=str(prov.get("connector") or ""),
                        source_id=sid_val,
                    )
                )

    def _add_existing(self, item: ExistingRow) -> None:
        if item.source_id:
            self.by_source_id[item.source_id].append(item)
        if item.session_id:
            self.by_session[item.session_id].append(item)
            canon = plan.canonical(item.session_id, self.policy.canonical_aliases)
            if canon and canon != item.session_id:
                self.by_session[canon].append(item)
            if item.is_group:
                self.known_groups.add(item.session_id)
                if canon:
                    self.known_groups.add(canon)
            if not item.self_sent and not item.deleted and item.actor not in _GENERIC_ACTORS:
                ak = source.restriction_key(item.actor)
                rk = source.restriction_key(item.session_name)
                if ak and ak != rk:
                    self.session_peer_actors[canon or item.session_id].add(ak)
        if item.session_name:
            fk = source.restriction_key(item.session_name)
            if fk:
                self.by_folded_name[fk].append(item)

    def register_batch_session(
        self,
        session_id: str,
        session_name: str,
        *,
        actor: str = "",
        self_sent: bool = False,
        is_group: bool = False,
    ) -> None:
        canon = plan.canonical(session_id, self.policy.canonical_aliases) if session_id else ""
        if session_id and session_name and not session_id.startswith("wx_amb_"):
            self.non_ambient_names[source.key(session_name)].add(canon)
        if session_id:
            if is_group:
                self.known_groups.add(session_id)
                if canon:
                    self.known_groups.add(canon)
            if not self_sent and actor not in _GENERIC_ACTORS:
                ak = source.restriction_key(actor)
                if ak:
                    self.session_peer_actors[canon or session_id].add(ak)

    def _ambient_name_unambiguous(self, session_id: str, session_name: str) -> bool:
        known = self.non_ambient_names.get(source.key(session_name))
        if not known:
            return True
        canon = plan.canonical(session_id, self.policy.canonical_aliases)
        return known == {canon}

    def _session_is_group(self, cand: Candidate, row: ExistingRow, session_ids: set[str]) -> bool:
        if cand.is_group or row.is_group:
            return True
        peer_actors: set[str] = set()
        for sid_val in session_ids:
            canon = plan.canonical(sid_val, self.policy.canonical_aliases)
            if sid_val in self.known_groups or canon in self.known_groups:
                return True
            peer_actors.update(self.session_peer_actors.get(sid_val, ()))
            if canon:
                peer_actors.update(self.session_peer_actors.get(canon, ()))
        return len(peer_actors) > 1

    def _cross_channel_actor_matches(self, cand: Candidate, row: ExistingRow, session_ids: set[str]) -> bool:
        if cand.self_sent:
            return True
        row_actor_key = source.restriction_key(row.actor)
        cand_actor_key = source.restriction_key(cand.actor)
        cand_room_key = source.restriction_key(cand.session_name)
        row_room_key = source.restriction_key(row.session_name)
        row_generic = row.actor in _GENERIC_ACTORS
        cand_generic = cand.actor in _GENERIC_ACTORS
        if self._session_is_group(cand, row, session_ids):
            return (
                not row_generic
                and not cand_generic
                and bool(row_actor_key)
                and row_actor_key not in {cand_room_key, row_room_key}
                and row_actor_key == cand_actor_key
            )
        if row_generic:
            return (
                row.kind == "visible_message"
                and row.actor == "peer"
                and not cand_generic
                and bool(cand_actor_key)
                and cand_actor_key in {cand_room_key, row_room_key}
            )
        if cand_generic:
            return False
        return bool(row_actor_key) and row_actor_key == cand_actor_key

    def evaluate(
        self,
        db: sqlite3.Connection,
        cand: Candidate,
        session_ids: set[str],
        batch_recalled_ids: set[str],
        batch_recalled_targets: set[tuple[str, str]],
    ) -> tuple[str | None, list[tuple[int, str]]]:
        """Return `(hard_verdict, compatible_cross_channel_matches)`.

        When `hard_verdict` is None, `compatible_cross_channel_matches` holds
        `(delta_ms, real_event_key)` pairs eligible for 1-to-1 cross-channel binding.
        """
        # 1. Explicit recall targeting this message (from Hub or this batch).
        if cand.source_id in batch_recalled_ids or cand.source_id in self.recalled_source_ids:
            return "recalled", []
        if cand.platform_id:
            for sid_val in session_ids:
                if (sid_val, cand.platform_id) in batch_recalled_targets or (
                    sid_val,
                    cand.platform_id,
                ) in self.recalled_targets:
                    return "recalled", []

        # 2. Exact source_id match in tombstones, replay guards, redactions, or active rows.
        if cand.source_id in self.deleted_source_ids or replay_guards.deleted_native(
            db, "wechat", CONNECTOR, cand.source_id
        ):
            return "withdrawn", []
        if cand.source_id in self.redacted_source_ids:
            return "redacted", []
        existing_same_id = self.by_source_id.get(cand.source_id, [])
        if existing_same_id:
            for row in existing_same_id:
                if row.deleted:
                    return "withdrawn", []
                if row.redacted:
                    return "redacted", []
                if row.recalled:
                    return "recalled", []
            for row in existing_same_id:
                if (
                    row.connector == CONNECTOR
                    and row.kind == "message"
                    and row.at == cand.t_start
                    and row.session_id == cand.session_id
                    and row.actor == cand.actor
                    and row.text == cand.normalized_text
                ):
                    return "existing", []
            return "conflict", []

        # 3. Cross-channel evidence (restrictions, withdrawals, recalls, and proven exact duplicates).
        ambient_sids: set[str] = set()
        for amb in (source.sid(cand.session_name), source.legacy_sid(cand.session_name)):
            if not amb:
                continue
            bound = _alias_target_for(amb, self.policy)
            if not bound or bound.issubset(session_ids):
                ambient_sids.add(amb)
        ambient_unambiguous = self._ambient_name_unambiguous(cand.session_id, cand.session_name)

        # Check conversation boundary deletion gaps on linked sessions.
        gap_sessions = set(session_ids) | (ambient_sids if ambient_unambiguous else set())
        for gs in gap_sessions:
            if any(abs(at - cand.t_start) <= CROSS_CHANNEL_WINDOW_MS for at, _ in replay_guards.gaps(db, gs)):
                return "withdrawn", []

        linked_rows: list[ExistingRow] = []
        seen_ids: set[int] = set()
        for s in session_ids | ambient_sids:
            for row in self.by_session.get(s, []):
                if id(row) not in seen_ids:
                    seen_ids.add(id(row))
                    linked_rows.append(row)
        folded = source.restriction_key(cand.session_name)
        if folded:
            for row in self.by_folded_name.get(folded, []):
                if id(row) not in seen_ids:
                    seen_ids.add(id(row))
                    linked_rows.append(row)

        best_by_event: dict[str, int] = {}
        for row in linked_rows:
            delta = abs(row.at - cand.t_start)
            if delta > CROSS_CHANNEL_WINDOW_MS:
                continue
            if row.self_sent != cand.self_sent:
                continue

            if row.session_id.startswith("wx_amb_"):
                row_bound = _alias_target_for(row.session_id, self.policy)
                row_owned_elsewhere = bool(row_bound and not (row_bound & session_ids))
            elif row.session_id and not cand.session_id.startswith("wx_amb_"):
                row_targets = {row.session_id} | _alias_target_for(row.session_id, self.policy)
                row_owned_elsewhere = not bool(row_targets & session_ids)
            else:
                row_owned_elsewhere = False

            is_direct_session = row.session_id in session_ids or (
                row.session_id in ambient_sids and ambient_unambiguous and not row_owned_elsewhere
            )
            is_folded_ambient = (
                bool(folded)
                and source.restriction_key(row.session_name) == folded
                and row.session_id.startswith("wx_amb_")
                and ambient_unambiguous
                and not row_owned_elsewhere
            )
            session_proven = is_direct_session or is_folded_ambient

            # Restrictions (deleted / redacted / recalled) fail closed across proven or exact-text matches,
            # while never letting a distinct real wxid session block another solely on display name.
            if row.redacted and not row_owned_elsewhere and (session_proven or row.text == cand.normalized_text):
                return "redacted", []
            if row.text != cand.normalized_text:
                continue
            if row.recalled and session_proven:
                return "recalled", []
            if row.deleted and session_proven:
                return "withdrawn", []

            # Proven exact active cross-channel match (visible_message / notification_message).
            if not session_proven or row.kind not in {"visible_message", "notification_message"}:
                continue
            if not self._cross_channel_actor_matches(cand, row, session_ids):
                continue
            event_key = row.event_id or f"{row.connector}\x00{row.source_id}"
            prev_delta = best_by_event.get(event_key)
            if prev_delta is None or delta < prev_delta:
                best_by_event[event_key] = delta

        matches = sorted((delta, key) for key, delta in best_by_event.items())
        return None, matches


def _build_local_event(raw_ev: Any, session_name: str, device_id: str, *, is_group: bool) -> dict[str, Any]:
    ctx = raw_ev.context if isinstance(raw_ev.context, dict) else {}
    prov = raw_ev.provenance
    content_in = raw_ev.content if isinstance(raw_ev.content, dict) else {}
    text = str(content_in.get("text") or "")

    out_context: dict[str, Any] = {
        "platform": "wechat",
        "session_id": str(ctx["session_id"]),
        "session_name": session_name,
        "is_group": bool(is_group),
        "capture_mode": MODE,
        "evidence_type": "local_archive",
        "recalled": False,
        "message_state": "active",
        "id_kind": str(ctx.get("id_kind") or "content_fingerprint"),
    }
    for opt_key in ("reply_to", "reply_to_id", "local_id", "source_time", "quote_text", "import_batch_sha256", "record_index"):
        val = ctx.get(opt_key)
        if val is not None and val != "":
            out_context[opt_key] = val

    out_content: dict[str, Any] = {
        "title": f"{session_name} · {raw_ev.actor}",
        "text": text,
    }
    if content_in.get("url"):
        out_content["url"] = str(content_in["url"])

    extra = {
        k: v
        for k, v in (prov.extra or {}).items()
        if k in {"batch_sha256", "record_index", "id_kind"}
    }
    return {
        "source": "wechat",
        "kind": "message",
        "actor": str(raw_ev.actor),
        "t_start": int(raw_ev.t_start),
        "t_end": int(raw_ev.t_start),
        "device_id": device_id,
        "episode_id": str(raw_ev.episode_id),
        "content": out_content,
        "context": out_context,
        "provenance": {
            "connector": CONNECTOR,
            "source_id": str(prov.source_id),
            "source_hash": str(prov.source_hash or ""),
            "locator": str(prov.locator or ""),
            "extra": extra,
        },
        "privacy": {
            "tier": "local_only",
            "device_bound": True,
            "locked": True,
            "pii_tags": ["unlisted_im_chat"],
        },
    }


def _db_snapshot(root: Path, db: sqlite3.Connection, inserted: set[str]) -> str:
    if inserted:
        row = db.execute(
            """
            SELECT count(*), coalesce(sum(revision), 0), coalesce(max(updated_at), 0)
              FROM raw_events
             WHERE source='wechat' AND source_id NOT IN (SELECT value FROM json_each(?))
            """,
            (json.dumps(sorted(inserted)),),
        ).fetchone()
    else:
        row = db.execute(
            """
            SELECT count(*), coalesce(sum(revision), 0), coalesce(max(updated_at), 0)
              FROM raw_events
             WHERE source='wechat'
            """
        ).fetchone()
    tomb_count = db.execute("SELECT count(*) FROM replay_tombstones").fetchone()[0]
    raw_stats = []
    for rel in ("raw/_tombstones.jsonl", "raw/_privacy_overrides.jsonl"):
        p = root / rel
        if os.path.lexists(p):
            info = source.local_file(p)
            raw_stats.append((info.st_ino, info.st_size, info.st_mtime_ns))
        else:
            raw_stats.append(None)
    return source.digest([tuple(row), tomb_count, raw_stats])


def _prospect(
    root: Path,
    db: sqlite3.Connection,
    device_id: str,
    issued: int,
) -> tuple[dict[str, Any], list[Candidate], ArchivePolicy, ScanResult, str]:
    policy = _load_policy(root)
    scan = _scan_archive_dirs(policy.dirs)
    counts: Counter[str] = Counter({k: 0 for k in _SUMMARY_COUNT_KEYS})
    unreadable_files = 0
    scan_capped = scan.scan_capped

    parser_allowlist: dict[str, Any] = {
        "allow_sessions": [],
        "exclude_sessions": [],
        "default_allowed_tier": "shareable",
        "session_tiers": {},
        "project_map": {},
        "self_names": list(policy.self_names),
        "watch_dirs": [],
        "session_aliases": {},
        "session_display_names": {},
    }

    batch_recalled_ids: set[str] = set()
    batch_recalled_targets: set[tuple[str, str]] = set()
    batch_suppressed_source_ids: dict[str, str] = {}
    staged: list[tuple[Candidate, set[str]]] = []
    seen_obs: dict[str, tuple[str, int, str, str, str]] = {}
    seen_counts: Counter[str] = Counter()
    conflicting_ids: set[str] = set()
    now_val = now_ms()
    events_seen = 0

    for file_idx, item in enumerate(scan.files):
        if scan_capped and events_seen >= MAX_EVENTS_PER_RUN:
            break
        try:
            raw_bytes = _read_verified_file_bytes(item)
            segments = _parse_file_segments(item, raw_bytes, parser_allowlist)
            if _file_signature(item.path) != item.signature:
                raise LocalArchiveError("state_changed", "Archive file changed during scan.")
        except LocalArchiveError:
            raise
        except (
            OSError,
            ValueError,
            KeyError,
            TypeError,
            OverflowError,
            RuntimeError,
            RecursionError,
            csv.Error,
            zipfile.BadZipFile,
        ):
            try:
                if _file_signature(item.path) != item.signature:
                    raise LocalArchiveError("state_changed", "Archive file changed during scan.") from None
            except LocalArchiveError:
                raise
            except (ValueError, OSError):
                raise LocalArchiveError("state_changed", "Archive file changed during scan.") from None
            unreadable_files += 1
            continue

        for parsed, audit in segments:
            for sup_sid, sup_reason in audit.raw_suppressed.items():
                batch_suppressed_source_ids.setdefault(sup_sid, sup_reason)

            for raw_ev in parsed:
                events_seen += 1
                if events_seen > MAX_EVENTS_PER_RUN:
                    scan_capped = True
                    break
                counts["parsed_messages"] += 1

                if not _is_explicit_wechat(raw_ev, audit):
                    counts["non_wechat"] += 1
                    continue

                ctx = raw_ev.context if isinstance(raw_ev.context, dict) else {}
                content_in = raw_ev.content if isinstance(raw_ev.content, dict) else {}
                raw_sid = str(ctx.get("session_id") or "").strip()
                raw_name = str(ctx.get("session_name") or raw_sid).strip()
                text = str(content_in.get("text") or "")
                raw_source_id = str(raw_ev.provenance.source_id or "").strip()

                def _suppress(reason: str, sid_key: str = raw_source_id) -> None:
                    counts[reason] += 1
                    if sid_key.startswith("wechat:"):
                        batch_suppressed_source_ids[sid_key] = reason

                if raw_ev.kind == "message_recall":
                    counts["recalled"] += 1
                    target = str(ctx.get("recalled_source_id") or "").strip()
                    if raw_sid and REF_ID_RE.fullmatch(target):
                        batch_recalled_ids.add(f"wechat:{raw_sid}:{target}")
                        batch_recalled_targets.add((raw_sid, target))
                        ok_s, sids, _, _ = _session_targets(raw_sid, raw_name, policy)
                        if ok_s:
                            for sv in sids:
                                batch_recalled_targets.add((sv, target))
                                batch_recalled_ids.add(f"wechat:{sv}:{target}")
                    continue

                if raw_ev.kind != "message":
                    _suppress("non_text")
                    continue

                # Plain-text recall notices that survived chat.py's noise filter.
                if source.RECALL.search(text) or parse_message_metadata(text).get("recalled"):
                    _suppress("recalled")
                    continue

                clean_body = "".join(c for c in text if unicodedata.category(c) != "Cf").strip()
                if not clean_body or source.MASKED.fullmatch(clean_body) or _DRAFT_PREFIX_RE.match(clean_body):
                    _suppress("placeholder")
                    continue

                msg_type = str(ctx.get("msg_type") or "text").strip().casefold()
                if (
                    _is_raw_non_text(raw_ev, audit)
                    or msg_type not in _PLAIN_MSG_TYPES
                    or text.startswith(_NON_PLAIN_PREFIXES)
                    or _NON_PLAIN_TOKEN_RE.match(clean_body)
                ):
                    _suppress("non_text")
                    continue

                if (
                    len(text) > 32_768
                    or len(raw_name) > 256
                    or "\x00" in text
                    or "\x00" in raw_name
                    or any(ord(ch) < 32 for ch in raw_name)
                    or any(ord(ch) < 32 and ch not in "\n\t\r" for ch in text)
                ):
                    _suppress("non_text")
                    continue

                if not (0 < int(raw_ev.t_start) <= now_val):
                    _suppress("invalid_time")
                    continue

                name_key = source.key(raw_name)
                if (
                    not name_key
                    or name_key in source.SYSTEM
                    or name_key.endswith("的聊天记录")
                    or name_key.startswith(("http://", "https://"))
                ):
                    _suppress("system")
                    continue

                ok_session, session_ids, restriction_set, display_name = _session_targets(raw_sid, raw_name, policy)
                if not ok_session:
                    _suppress("ambiguous")
                    continue

                if restriction_set & policy.excluded:
                    _suppress("excluded")
                    continue

                if restriction_set & policy.redacted_sessions:
                    _suppress("redacted")
                    continue

                if any(a <= int(raw_ev.t_start) < b for a, b in policy.windows):
                    _suppress("paused")
                    continue

                if _contains_credentials(
                    text,
                    str(content_in.get("url") or ""),
                    str(ctx.get("quote_text") or ""),
                    display_name,
                    str(raw_ev.actor or ""),
                ):
                    _suppress("protected")
                    continue

                if not raw_source_id or not raw_source_id.startswith("wechat:"):
                    counts["ambiguous"] += 1
                    continue

                norm_text = source.normalized(text)
                actor = str(raw_ev.actor or "unknown")
                t_start = int(raw_ev.t_start)
                is_group = bool(ctx.get("is_group", False)) or raw_sid.casefold().endswith("@chatroom")
                obs = ("message", t_start, raw_sid, actor, norm_text)
                seen_counts[raw_source_id] += 1
                prior_obs = seen_obs.get(raw_source_id)
                if prior_obs is not None:
                    if prior_obs != obs:
                        conflicting_ids.add(raw_source_id)
                    continue
                seen_obs[raw_source_id] = obs

                platform_id = None
                if ctx.get("id_kind") == "platform_id":
                    prefix = f"wechat:{raw_sid}:"
                    if raw_source_id.startswith(prefix):
                        maybe_pid = raw_source_id[len(prefix) :]
                        if REF_ID_RE.fullmatch(maybe_pid):
                            platform_id = maybe_pid

                event_dict = _build_local_event(raw_ev, display_name, device_id, is_group=is_group)
                cand = Candidate(
                    source_id=raw_source_id,
                    session_id=raw_sid,
                    session_name=display_name,
                    platform_id=platform_id,
                    is_group=is_group,
                    actor=actor,
                    self_sent=(actor == "self"),
                    t_start=t_start,
                    normalized_text=norm_text,
                    observation=obs,
                    event=event_dict,
                    file_index=file_idx,
                )
                staged.append((cand, session_ids))
            if scan_capped and events_seen >= MAX_EVENTS_PER_RUN:
                break

    timestamps = [
        c.t_start
        for c, _ in staged
        if c.source_id not in conflicting_ids and c.source_id not in batch_suppressed_source_ids
    ]
    history = ArchiveHistory(root, db, policy, timestamps)
    for cand, _ in staged:
        if cand.source_id not in conflicting_ids and cand.source_id not in batch_suppressed_source_ids:
            history.register_batch_session(
                cand.session_id,
                cand.session_name,
                actor=cand.actor,
                self_sent=cand.self_sent,
                is_group=cand.is_group,
            )

    verdicts: dict[int, str] = {}
    cc_pairs: list[tuple[int, int, str, str, int]] = []
    for idx, (cand, session_ids) in enumerate(staged):
        if cand.source_id in conflicting_ids or cand.source_id in batch_suppressed_source_ids:
            counts["conflict"] += seen_counts[cand.source_id]
            continue
        if seen_counts[cand.source_id] > 1:
            counts["duplicate_in_batch"] += seen_counts[cand.source_id] - 1
        hard_verdict, matches = history.evaluate(
            db, cand, session_ids, batch_recalled_ids, batch_recalled_targets
        )
        if hard_verdict is not None:
            verdicts[idx] = hard_verdict
        else:
            for delta, event_key in matches:
                cc_pairs.append((delta, cand.t_start, cand.source_id, event_key, idx))

    # Bound one real Hub event to at most one exported occurrence (closest timestamp first).
    cc_pairs.sort()
    matched_cands: set[int] = set()
    consumed_events: set[str] = set()
    for _, _, _, event_key, idx in cc_pairs:
        if idx in matched_cands or event_key in consumed_events:
            continue
        matched_cands.add(idx)
        consumed_events.add(event_key)
        verdicts[idx] = "cross_channel_existing"

    eligible: list[Candidate] = []
    for idx, (cand, _) in enumerate(staged):
        if cand.source_id in conflicting_ids or cand.source_id in batch_suppressed_source_ids:
            continue
        verdict = verdicts.get(idx, "eligible")
        counts[verdict] += 1
        if verdict == "eligible":
            eligible.append(cand)

    final_scan = ScanResult(
        files=scan.files,
        skipped_unsafe_files=scan.skipped_unsafe_files,
        skipped_dirs=scan.skipped_dirs,
        unreadable_files=unreadable_files,
        scan_capped=scan_capped,
    )
    db_snap = _db_snapshot(root, db, set())
    db_ident = restore._check_database(root)
    if _load_policy(root) != policy:
        raise LocalArchiveError("state_changed", "Settings changed during scan.")
    for sf in final_scan.files:
        try:
            if _file_signature(sf.path) != sf.signature:
                raise LocalArchiveError("state_changed", "Archive file changed during scan.")
        except (ValueError, OSError):
            raise LocalArchiveError("state_changed", "Archive file changed during scan.") from None

    plan_digest = source.digest(
        [
            issued,
            db_ident,
            policy.scope,
            [sf.signature for sf in final_scan.files],
            [c.event for c in eligible],
            db_snap,
        ]
    )
    degraded = bool(final_scan.skipped_unsafe_files or final_scan.unreadable_files or final_scan.scan_capped)
    summary: dict[str, Any] = {
        "status": "degraded" if degraded else "ok",
        "mode": "preview",
        "skipped": max(0, counts["parsed_messages"] - len(eligible)),
        "dirs_configured": len(policy.dirs),
        "files_scanned": len(final_scan.files),
        "skipped_unsafe_files": final_scan.skipped_unsafe_files,
        "unreadable_files": final_scan.unreadable_files,
        "skipped_dirs": final_scan.skipped_dirs,
        "scan_capped": final_scan.scan_capped,
        **{k: counts[k] for k in _SUMMARY_COUNT_KEYS},
        "plan": f"{issued}.{plan_digest}",
    }
    return summary, eligible, policy, final_scan, db_snap


def _ensure_receipt_dir(root: Path, *, create: bool) -> Path:
    cur = root
    for idx, part in enumerate(RECEIPT_DIR_PARTS):
        cur = cur / part
        try:
            st = cur.lstat()
        except FileNotFoundError:
            if not create:
                raise LocalArchiveError("no_receipt", "No local archive undo receipt exists.") from None
            try:
                os.mkdir(cur, 0o700)
            except FileExistsError:
                pass
            except OSError:
                raise LocalArchiveError("invalid_receipt", "Cannot create protected receipt directory.") from None
            st = cur.lstat()
        except OSError:
            raise LocalArchiveError("invalid_receipt", "Receipt directory is unavailable.") from None
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid():
            raise LocalArchiveError("invalid_receipt", "Unsafe receipt directory.")
        if idx == len(RECEIPT_DIR_PARTS) - 1 and st.st_mode & 0o077:
            raise LocalArchiveError("invalid_receipt", "Receipt directory permissions are too broad.")
    if cur.resolve() != cur.absolute() or not safe_directory(cur):
        raise LocalArchiveError("invalid_receipt", "Unsafe receipt directory chain.")
    return cur


def _list_receipt_ids(rdir: Path) -> list[str]:
    found: list[str] = []
    with os.scandir(rdir) as it:
        for entry in it:
            if entry.name.startswith("."):
                continue
            if entry.is_symlink():
                raise LocalArchiveError("invalid_receipt", "Unsafe entry in receipt directory.")
            if not entry.name.endswith(".json"):
                raise LocalArchiveError("invalid_receipt", "Unexpected file in receipt directory.")
            stem = entry.name[:-5]
            if not RECEIPT_ID_RE.fullmatch(stem):
                raise LocalArchiveError("invalid_receipt", "Invalid receipt identifier in receipt directory.")
            found.append(stem)
    return found


def _next_receipt_id(rdir: Path) -> str:
    existing = _list_receipt_ids(rdir)
    max_ts = max((int(rid.partition("_")[0]) for rid in existing), default=0)
    ts = max(now_ms(), max_ts + 1)
    return f"{ts:013d}_{secrets.token_hex(8)}"


def _resolve_receipt_path(root: Path, receipt_id: str | None) -> tuple[str, Path]:
    rdir = _ensure_receipt_dir(root, create=False)
    if receipt_id is None or receipt_id == "" or receipt_id == "latest":
        found = _list_receipt_ids(rdir)
        if not found:
            raise LocalArchiveError("no_receipt", "No local archive undo receipt exists.")
        rid = max(found)
        return rid, rdir / f"{rid}.json"

    if not isinstance(receipt_id, str) or not RECEIPT_ID_RE.fullmatch(receipt_id):
        raise LocalArchiveError("invalid_receipt", "Invalid undo receipt identifier.")
    target = rdir / f"{receipt_id}.json"
    if not os.path.lexists(target):
        raise LocalArchiveError("no_receipt", "Requested undo receipt does not exist.")
    return receipt_id, target


def _verify_same_state(
    root: Path,
    db_identity: tuple[int, int],
    policy: ArchivePolicy,
    scan: ScanResult,
) -> None:
    try:
        if restore._check_database(root) != db_identity:
            raise LocalArchiveError("state_changed", "Database changed during import.")
    except LocalArchiveError:
        raise
    except (ValueError, OSError):
        raise LocalArchiveError("state_changed", "Database became unavailable.") from None
    if _load_policy(root) != policy:
        raise LocalArchiveError("state_changed", "Controls or permissions changed during import.")
    for sf in scan.files:
        try:
            if _file_signature(sf.path) != sf.signature:
                raise LocalArchiveError("state_changed", "Archive file changed during import.")
        except (ValueError, OSError):
            raise LocalArchiveError("state_changed", "Archive file changed during import.") from None


def preview(data_dir: Path | str) -> dict[str, Any]:
    """Read-only preview of eligible local WeChat archive messages."""
    root = _check_safe_root(data_dir)
    try:
        original = restore._check_database(root)
        with _read_index(root) as db:
            db.execute("PRAGMA temp_store=MEMORY")
            db.execute("BEGIN")
            summary, _, _, _, _ = _prospect(root, db, default_device_id(), now_ms())
        if original != restore._check_database(root):
            raise LocalArchiveError("state_changed", "Database changed during preview.")
    except LocalArchiveError:
        raise
    except (ValueError, OSError, sqlite3.Error):
        raise LocalArchiveError("unavailable", "Unable to inspect local archive state.") from None
    return summary


def apply(data_dir: Path | str, *, plan_id: str | None = None) -> dict[str, Any]:
    """Import eligible ordinary WeChat text strictly as local_only + locked + device_bound."""
    root = _check_safe_root(data_dir)
    issued = now_ms()
    if plan_id is not None:
        if not isinstance(plan_id, str) or not PLAN_ID_RE.fullmatch(plan_id):
            raise LocalArchiveError("stale_plan", "A valid preview plan identifier is required.")
        issued = int(plan_id.partition(".")[0])
        if not 0 <= now_ms() - issued < PLAN_TTL_MS:
            raise LocalArchiveError("stale_plan", "Preview plan has expired.")

    try:
        db_identity = restore._check_database(root)
        device_id = default_device_id()
        with _read_index(root) as db:
            db.execute("PRAGMA temp_store=MEMORY")
            db.execute("BEGIN")
            summary, eligible, policy, scan, db_snap = _prospect(root, db, device_id, issued)
    except LocalArchiveError:
        raise
    except (ValueError, OSError, sqlite3.Error):
        raise LocalArchiveError("unavailable", "Unable to inspect local archive state.") from None

    if plan_id is not None and not hmac.compare_digest(plan_id, summary["plan"]):
        raise LocalArchiveError("stale_plan", "Inputs changed since preview; run preview again.")

    base_out = {k: v for k, v in summary.items() if k != "plan"}
    base_out["mode"] = "apply"
    if not eligible:
        base_out.update(
            {
                "created": 0,
                "updated": 0,
                "receipt_id": None,
                "ingest": {"created": 0, "updated": 0, "existing": summary["existing"]},
            }
        )
        return base_out

    rdir = _ensure_receipt_dir(root, create=True)
    receipt_id = _next_receipt_id(rdir)
    receipt_path = rdir / f"{receipt_id}.json"
    token = secrets.token_hex(32)
    try:
        restore._save_receipt(receipt_path, token, require_private_dir=True)
    except (ValueError, OSError):
        raise LocalArchiveError("invalid_receipt", "Cannot write protected undo receipt.") from None

    inserted: set[str] = set()
    # The Hub may already have flushed a fully validated event if a physical
    # commit fails. Keep that batch's private receipt for L0 recovery and undo.
    validated = False
    try:
        with closing(restore.SupplementStore(root, kind="message", connector=CONNECTOR, mode=MODE)) as store:
            for cand in eligible:
                _verify_same_state(root, db_identity, policy, scan)
                event_id = new_ulid("ev_")
                with store.batch_write():
                    _verify_same_state(root, db_identity, policy, scan)
                    db = store._batch.conn
                    if db_snap != _db_snapshot(root, db, inserted):
                        raise LocalArchiveError("state_changed", "Hub history changed concurrently.")
                    if db.execute(
                        "SELECT 1 FROM raw_events WHERE source='wechat' AND source_id=? LIMIT 1",
                        (cand.source_id,),
                    ).fetchone():
                        raise LocalArchiveError("conflict", "Concurrent record with matching identifier.")
                    if replay_guards.deleted_native(db, "wechat", CONNECTOR, cand.source_id):
                        raise LocalArchiveError("state_changed", "Record was withdrawn concurrently.")
                    payload = {
                        **cand.event,
                        "id": event_id,
                        "provenance": {
                            **cand.event["provenance"],
                            "extra": {
                                **cand.event["provenance"]["extra"],
                                PROOF_KEY: restore._tag(token, cand.event),
                            },
                        },
                        "privacy": {
                            "tier": "local_only",
                            "device_bound": True,
                            "locked": True,
                            "pii_tags": ["unlisted_im_chat"],
                        },
                    }
                    result = store.ingest_event(payload)
                    if (
                        result.get("status") != "created"
                        or (result.get("event") or {}).get("id") != event_id
                    ):
                        raise LocalArchiveError("conflict", "Unexpected non-create ingest receipt.")
                    stored_privacy = (result.get("event") or {}).get("privacy") or {}
                    if (
                        stored_privacy.get("tier") != "local_only"
                        or stored_privacy.get("locked") is not True
                        or stored_privacy.get("device_bound") is not True
                    ):
                        raise LocalArchiveError("state_changed", "Privacy invariant check failed.")
                    if len(store._batch.deferred_archives) != 1:
                        raise LocalArchiveError("conflict", "Unexpected number of pending records.")
                    # Each message is its own transaction. A changed setting or
                    # source between messages stops the next one at its entry.
                    validated = True
                inserted.add(cand.source_id)
    except LocalArchiveError:
        if not validated:
            try:
                os.unlink(receipt_path)
            except OSError:
                pass
        raise
    except (ValueError, OSError, TypeError, sqlite3.Error):
        if not validated:
            try:
                os.unlink(receipt_path)
            except OSError:
                pass
        raise LocalArchiveError(
            "write_failed",
            "Local archive write failed before confirmation.",
        ) from None

    base_out.update(
        {
            "created": len(inserted),
            "updated": 0,
            "receipt_id": receipt_id,
            "ingest": {"created": len(inserted), "updated": 0, "existing": summary["existing"]},
        }
    )
    return base_out


def _run_undo(data_dir: Path | str, *, receipt_id: str | None = None, preview_only: bool = False) -> dict[str, Any]:
    root = _check_safe_root(data_dir)
    rid, receipt_path = _resolve_receipt_path(root, receipt_id)
    try:
        info = source.local_file(receipt_path)
        data = source.strict_json(receipt_path)
    except (ValueError, TypeError, OSError):
        raise LocalArchiveError("invalid_receipt", "Undo receipt is invalid or unreadable.") from None
    token = data.get("undo")
    if (
        info.st_mode & 0o077
        or data.get("version") != 1
        or not isinstance(token, str)
        or not re.fullmatch(r"[0-9a-f]{64}", token)
    ):
        raise LocalArchiveError("invalid_receipt", "Undo receipt failed integrity validation.")

    try:
        db_identity = restore._check_database(root)
    except (ValueError, OSError):
        raise LocalArchiveError("invalid_data_dir", "Hub database is unavailable.") from None

    with closing(HubStore(root, read_only=preview_only)) as store, store._tx(not preview_only) as db:
        overrides = store.raw_log.privacy_overrides()
        ids: list[str] = []
        preserved = 0
        for row in db.execute(
            """
            SELECT id, revision, project, privacy_tier, source_id, event_json
              FROM raw_events
             WHERE source='wechat' AND connector=? AND kind='message' AND deleted=0
            """,
            (CONNECTOR,),
        ):
            if not row["event_json"]:
                continue
            item = json.loads(row["event_json"])
            proof = (item.get("provenance") or {}).get("extra", {}).get(PROOF_KEY)
            if not isinstance(proof, str) or not hmac.compare_digest(proof, restore._tag(token, item)):
                continue
            if (
                item.get("id") != row["id"]
                or item["provenance"]["source_id"] != row["source_id"]
                or item["context"].get("capture_mode") != MODE
                or not restore._unchanged(row, item, store.raw_log)
                or row["privacy_tier"] != "local_only"
                or item["privacy"].get("locked") is not True
                or item["privacy"].get("device_bound") is not True
                or row["id"] in overrides
                or restore._cited(store, db, row["id"])
            ):
                preserved += 1
            else:
                ids.append(row["id"])
        if db_identity != restore._check_database(root):
            raise LocalArchiveError("state_changed", "Database changed during undo.")
        if preview_only:
            return {
                "status": "ok",
                "mode": "preview_undo",
                "receipt_id": rid,
                "reversible": len(ids),
                "preserved": preserved,
            }
        if ids:
            result = store._soft_delete_raw_ids_in_tx(
                db, ids, now=now_ms(), record_tombstones=True, record_replay_guards=True
            )
            if result["deleted"] != len(ids):
                raise LocalArchiveError("state_changed", "Incomplete withdrawal.")
        return {
            "status": "ok",
            "mode": "undo",
            "receipt_id": rid,
            "reverted": len(ids),
            "preserved": preserved,
        }


def preview_undo(data_dir: Path | str, *, receipt_id: str | None = None) -> dict[str, Any]:
    """Read-only preview of reversible vs preserved rows for a scoped undo receipt."""
    return _run_undo(data_dir, receipt_id=receipt_id, preview_only=True)


def undo(data_dir: Path | str, *, receipt_id: str | None = None) -> dict[str, Any]:
    """Revert unchanged, uncited local-only rows from a scoped undo receipt."""
    return _run_undo(data_dir, receipt_id=receipt_id, preview_only=False)


class _SafeArgumentParser(argparse.ArgumentParser):
    """Never echo raw paths or arguments to stderr on CLI errors."""

    def error(self, message: str) -> None:
        print(
            json.dumps(
                {
                    "status": "error",
                    "reason": "invalid_arguments",
                    "notes": ["Invalid CLI arguments."],
                },
                sort_keys=True,
            )
        )
        self.exit(2)


def main(argv: list[str] | None = None) -> int:
    parser = _SafeArgumentParser(prog="local_archive.py", add_help=True)
    parser.add_argument("--data-dir", default=None, help="Absolute path to existing Hub data directory.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apply", action="store_true", help="Import eligible WeChat text locally.")
    mode.add_argument(
        "--preview-undo",
        nargs="?",
        const="latest",
        default=None,
        metavar="RECEIPT_ID",
        help="Read-only preview of undo for the latest or specified receipt ID.",
    )
    mode.add_argument(
        "--undo",
        nargs="?",
        const="latest",
        default=None,
        metavar="RECEIPT_ID",
        help="Revert unchanged rows for the latest or specified receipt ID.",
    )
    parser.add_argument("--plan", default=None, metavar="PLAN_ID", help="Optional preview plan ID for --apply.")
    opts = parser.parse_args(argv)

    if opts.plan is not None and not opts.apply:
        parser.error("--plan requires --apply")

    data_dir = opts.data_dir if opts.data_dir is not None else os.environ.get("RAW_MEMORY_DATA_DIR")
    if not data_dir:
        parser.error("--data-dir is required")

    try:
        if opts.preview_undo is not None:
            output = preview_undo(data_dir, receipt_id=opts.preview_undo)
        elif opts.undo is not None:
            output = undo(data_dir, receipt_id=opts.undo)
        elif opts.apply:
            output = apply(data_dir, plan_id=opts.plan)
        else:
            output = preview(data_dir)
    except LocalArchiveError as exc:
        print(
            json.dumps(
                {
                    "status": "error",
                    "reason": exc.reason,
                    "notes": [exc.note],
                },
                sort_keys=True,
            )
        )
        return 1
    except (ValueError, OSError, TypeError, RecursionError, AttributeError, KeyError, sqlite3.Error):
        print(
            json.dumps(
                {
                    "status": "error",
                    "reason": "unavailable",
                    "notes": ["Check settings, selected local archive directories, and receipts before retrying."],
                },
                sort_keys=True,
            )
        )
        return 1

    print(json.dumps(output, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
