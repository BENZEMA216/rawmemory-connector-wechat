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
from context_hub.models import now_ms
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


def _forbidden_watch_roots(root: Path, canonical_raw: dict[str, Any], legacy_raw: dict[str, Any]) -> list[Path]:
    forbidden: list[Path] = [root, chat.default_chat_inbox_dir(root)]
    for cfg in (canonical_raw, legacy_raw):
        for entry in cfg.get("watch_dirs") or []:
            if not isinstance(entry, str) or not entry.strip():
                continue
            norm = Path(os.path.normpath(os.path.expanduser(entry.strip())))
            if norm.is_absolute():
                forbidden.append(norm)
                try:
                    resolved = norm.resolve(strict=True)
                    if resolved != norm:
                        forbidden.append(resolved)
                except OSError:
                    pass
    return forbidden


def _validate_archive_dirs(
    raw_dirs: Any,
    root: Path,
    canonical_raw: dict[str, Any],
    legacy_raw: dict[str, Any],
) -> tuple[Path, ...]:
    if not isinstance(raw_dirs, list) or not raw_dirs or len(raw_dirs) > MAX_ARCHIVE_DIRS:
        raise LocalArchiveError("invalid_archive_dirs", "Valid non-empty local_archive_dirs is required.")
    forbidden = _forbidden_watch_roots(root, canonical_raw, legacy_raw)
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

    dirs = _validate_archive_dirs(raw.get("local_archive_dirs"), root, raw, legacy)

    excluded: set[str] = set()
    redacted_sessions: set[str] = set()
    for group in (legacy, raw):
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
        k.strip(): v.strip()
        for k, v in (legacy.get("session_aliases") or {}).items()
        if k.strip() and v.strip()
    }
    display_names = {
        **{
            k.strip(): v.strip()
            for k, v in (legacy.get("session_display_names") or {}).items()
            if k.strip() and v.strip()
        },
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


def _non_wechat_rows(raw_bytes: bytes, filename: str) -> set[tuple[str, int]]:
    """Identify CSV/generic JSONL/JSON-list rows that declare a non-WeChat platform.

    Hub's chat.py treats `platform` on these three flat formats as a presence check
    while defaulting detected_platform to 'wechat'. Checking the raw value closes
    that gap without duplicating chat.py's parsing logic.
    """
    suffix = Path(filename).suffix.casefold()
    bad: set[tuple[str, int]] = set()
    if suffix == ".zip":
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
                    break
                cap = min(chat._MAX_ZIP_MEMBER_BYTES, remaining)
                if info.file_size > cap:
                    continue
                count += 1
                if count > chat._MAX_ZIP_FILES:
                    break
                member_bytes = chat._read_zip_member_bounded(zf, info, cap)
                if member_bytes is None:
                    continue
                total_decompressed += len(member_bytes)
                bad.update(_non_wechat_rows(member_bytes, base))
        return bad

    if suffix == ".csv":
        text = chat._decode_chat_bytes(raw_bytes)
        for idx, row in enumerate(csv.DictReader(io.StringIO(text), strict=True), 1):
            plat = str(row.get("platform") or "").strip().casefold()
            if plat and plat != "wechat":
                bad.add((filename, idx))
        return bad

    if suffix == ".jsonl":
        text = chat._decode_chat_bytes(raw_bytes)
        for idx, line in enumerate(text.splitlines(), 1):
            stripped = line.strip()
            if not stripped:
                continue
            obj = json.loads(stripped)
            if not isinstance(obj, dict):
                continue
            if obj.get("_type") in {"header", "member", "message"}:
                continue
            if obj.get("schema") in {"chat-archive-delta/v1", "wechat-archive-delta/v1"}:
                continue
            plat = str(obj.get("platform") or "").strip().casefold()
            if plat and plat != "wechat":
                bad.add((filename, idx))
        return bad

    if suffix == ".json":
        text = chat._decode_chat_bytes(raw_bytes)
        payload = json.loads(text)
        if isinstance(payload, list):
            for idx, msg in enumerate(payload, 1):
                if isinstance(msg, dict):
                    plat = str(msg.get("platform") or "").strip().casefold()
                    if plat and plat != "wechat":
                        bad.add((filename, idx))
    return bad


def _is_explicit_wechat(event: Any, non_wechat_rows: set[tuple[str, int]]) -> bool:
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
    fname = str(ctx.get("import_filename") or "")
    rec_idx = ctx.get("record_index")
    return not (isinstance(rec_idx, int) and (fname, rec_idx) in non_wechat_rows)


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
    if detect_secrets(combined) or source.CREDENTIAL.search(combined):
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


def _session_targets(
    raw_sid: str,
    raw_name: str,
    policy: ArchivePolicy,
) -> tuple[bool, set[str], set[str], str]:
    """Return `(ok, canonical_session_ids, restriction_targets, display_name)`."""
    if not raw_sid or not SESSION_ID_RE.fullmatch(raw_sid):
        return False, set(), set(), ""
    disp = source.display(raw_name) or raw_name
    legacy_disp = " ".join(disp.translate(source.STRIP_DOT_CONFUSABLES).split())

    base_keys = {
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
    base_keys.discard("")

    canon_targets: set[str] = set()
    legacy_targets: set[str] = set()
    all_hops: set[str] = set(base_keys)

    for alias_map, target_set in (
        (policy.canonical_aliases, canon_targets),
        (policy.legacy_aliases, legacy_targets),
    ):
        for k in base_keys:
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
    all_hops.add(source.sid(final_name))
    all_hops.add(source.legacy_sid(final_name))
    all_hops.discard("")

    # Equivalence set of session IDs (for cross-channel and recall/withdrawal lookup).
    session_ids = {raw_sid, resolved_sid}
    for alias_map in (policy.canonical_aliases, policy.legacy_aliases):
        for k in alias_map:
            target = plan.canonical(k, alias_map)
            if target in session_ids:
                session_ids.add(k)

    restriction_set = {rk for item in all_hops for rk in source.restriction_keys(item)}
    return True, session_ids, restriction_set, final_name


class ArchiveHistory:
    """Read-only index of existing WeChat rows, recalls, tombstones, and L0 records."""

    def __init__(self, root: Path, db: sqlite3.Connection, policy: ArchivePolicy, timestamps: list[int]) -> None:
        self.policy = policy
        self.by_source_id: dict[str, list[ExistingRow]] = defaultdict(list)
        self.by_session: dict[str, list[ExistingRow]] = defaultdict(list)
        self.by_folded_name: dict[str, list[ExistingRow]] = defaultdict(list)
        self.non_ambient_names: dict[str, set[str]] = defaultdict(set)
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
        if item.session_name:
            fk = source.restriction_key(item.session_name)
            if fk:
                self.by_folded_name[fk].append(item)

    def register_batch_session(self, session_id: str, session_name: str) -> None:
        if session_id and session_name and not session_id.startswith("wx_amb_"):
            self.non_ambient_names[source.key(session_name)].add(
                plan.canonical(session_id, self.policy.canonical_aliases)
            )

    def _ambient_name_unambiguous(self, session_id: str, session_name: str) -> bool:
        known = self.non_ambient_names.get(source.key(session_name))
        if not known:
            return True
        canon = plan.canonical(session_id, self.policy.canonical_aliases)
        return known == {canon}

    def classify(
        self,
        db: sqlite3.Connection,
        cand: Candidate,
        session_ids: set[str],
        batch_recalled_ids: set[str],
        batch_recalled_targets: set[tuple[str, str]],
    ) -> str:
        # 1. Explicit recall targeting this message (from Hub or this batch).
        if cand.source_id in batch_recalled_ids or cand.source_id in self.recalled_source_ids:
            return "recalled"
        if cand.platform_id:
            for sid_val in session_ids:
                if (sid_val, cand.platform_id) in batch_recalled_targets or (
                    sid_val,
                    cand.platform_id,
                ) in self.recalled_targets:
                    return "recalled"

        # 2. Exact source_id match in tombstones, replay guards, redactions, or active rows.
        if cand.source_id in self.deleted_source_ids or replay_guards.deleted_native(
            db, "wechat", CONNECTOR, cand.source_id
        ):
            return "withdrawn"
        if cand.source_id in self.redacted_source_ids:
            return "redacted"
        existing_same_id = self.by_source_id.get(cand.source_id, [])
        if existing_same_id:
            for row in existing_same_id:
                if row.deleted:
                    return "withdrawn"
                if row.redacted:
                    return "redacted"
                if row.recalled:
                    return "recalled"
            for row in existing_same_id:
                if (
                    row.connector == CONNECTOR
                    and row.kind == "message"
                    and row.at == cand.t_start
                    and row.session_id == cand.session_id
                    and row.actor == cand.actor
                    and row.text == cand.normalized_text
                ):
                    return "existing"
            return "conflict"

        # 3. Cross-channel evidence (restrictions, withdrawals, recalls, and proven exact duplicates).
        ambient_sids = {
            s
            for s in (source.sid(cand.session_name), source.legacy_sid(cand.session_name))
            if s
        }
        ambient_unambiguous = self._ambient_name_unambiguous(cand.session_id, cand.session_name)

        # Check conversation boundary deletion gaps on linked sessions.
        gap_sessions = set(session_ids) | (ambient_sids if ambient_unambiguous else set())
        for gs in gap_sessions:
            if any(abs(at - cand.t_start) <= CROSS_CHANNEL_WINDOW_MS for at, _ in replay_guards.gaps(db, gs)):
                return "withdrawn"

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

        matched_active_cross_channel = False
        for row in linked_rows:
            delta = abs(row.at - cand.t_start)
            if delta > CROSS_CHANNEL_WINDOW_MS:
                continue
            if row.self_sent != cand.self_sent:
                continue

            is_direct_session = row.session_id in session_ids or (
                row.session_id in ambient_sids and ambient_unambiguous
            )
            is_folded_ambient = (
                bool(folded)
                and source.restriction_key(row.session_name) == folded
                and row.session_id.startswith("wx_amb_")
                and ambient_unambiguous
            )
            session_proven = is_direct_session or is_folded_ambient

            # Restrictions (deleted / redacted / recalled) fail closed across proven or exact-text matches.
            if row.redacted and (session_proven or row.text == cand.normalized_text):
                return "redacted"
            if row.text != cand.normalized_text:
                continue
            if row.recalled and session_proven:
                return "recalled"
            if row.deleted and session_proven:
                return "withdrawn"

            # Proven exact active cross-channel match (visible_message / notification_message).
            if not session_proven or row.kind not in {"visible_message", "notification_message"}:
                continue
            if (cand.is_group or row.is_group) and not cand.self_sent:
                if row.actor in {"", "peer", "unknown", cand.session_name}:
                    continue
                if source.restriction_key(row.actor) != source.restriction_key(cand.actor):
                    continue
            matched_active_cross_channel = True

        if matched_active_cross_channel:
            return "cross_channel_existing"
        return "eligible"


def _build_local_event(raw_ev: Any, session_name: str, device_id: str) -> dict[str, Any]:
    ctx = raw_ev.context if isinstance(raw_ev.context, dict) else {}
    prov = raw_ev.provenance
    content_in = raw_ev.content if isinstance(raw_ev.content, dict) else {}
    text = str(content_in.get("text") or "")

    out_context: dict[str, Any] = {
        "platform": "wechat",
        "session_id": str(ctx["session_id"]),
        "session_name": session_name,
        "is_group": bool(ctx.get("is_group", False)),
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
            non_wechat_rows = _non_wechat_rows(raw_bytes, item.path.name)
            parsed = chat.parse_chat_export_file(
                item.path,
                allowlist=parser_allowlist,
                require_complete=True,
                manual_import=True,
            )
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

        for raw_ev in parsed:
            events_seen += 1
            if events_seen > MAX_EVENTS_PER_RUN:
                scan_capped = True
                break
            counts["parsed_messages"] += 1

            if not _is_explicit_wechat(raw_ev, non_wechat_rows):
                counts["non_wechat"] += 1
                continue

            ctx = raw_ev.context if isinstance(raw_ev.context, dict) else {}
            content_in = raw_ev.content if isinstance(raw_ev.content, dict) else {}
            raw_sid = str(ctx.get("session_id") or "").strip()
            raw_name = str(ctx.get("session_name") or raw_sid).strip()
            text = str(content_in.get("text") or "")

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
                counts["non_text"] += 1
                continue

            # Plain-text recall notices that survived chat.py's noise filter.
            if source.RECALL.search(text) or parse_message_metadata(text).get("recalled"):
                counts["recalled"] += 1
                continue

            msg_type = str(ctx.get("msg_type") or "text").strip().casefold()
            if msg_type not in _PLAIN_MSG_TYPES or text.startswith(_NON_PLAIN_PREFIXES):
                counts["non_text"] += 1
                continue

            clean_body = "".join(c for c in text if unicodedata.category(c) != "Cf").strip()
            if not clean_body or source.MASKED.fullmatch(clean_body) or clean_body.startswith("[草稿]"):
                counts["placeholder"] += 1
                continue
            if (
                len(text) > 32_768
                or len(raw_name) > 256
                or "\x00" in text
                or "\x00" in raw_name
                or any(ord(ch) < 32 for ch in raw_name)
                or any(ord(ch) < 32 and ch not in "\n\t\r" for ch in text)
            ):
                counts["non_text"] += 1
                continue

            if not (0 < int(raw_ev.t_start) <= now_val):
                counts["invalid_time"] += 1
                continue

            name_key = source.key(raw_name)
            if (
                not name_key
                or name_key in source.SYSTEM
                or name_key.endswith("的聊天记录")
                or name_key.startswith(("http://", "https://"))
            ):
                counts["system"] += 1
                continue

            ok_session, session_ids, restriction_set, display_name = _session_targets(raw_sid, raw_name, policy)
            if not ok_session:
                counts["ambiguous"] += 1
                continue

            if restriction_set & policy.excluded:
                counts["excluded"] += 1
                continue

            if restriction_set & policy.redacted_sessions:
                counts["redacted"] += 1
                continue

            if any(a <= int(raw_ev.t_start) < b for a, b in policy.windows):
                counts["paused"] += 1
                continue

            if _contains_credentials(
                text,
                str(content_in.get("url") or ""),
                str(ctx.get("quote_text") or ""),
                display_name,
                str(raw_ev.actor or ""),
            ):
                counts["protected"] += 1
                continue

            source_id = str(raw_ev.provenance.source_id or "").strip()
            if not source_id or not source_id.startswith("wechat:"):
                counts["ambiguous"] += 1
                continue

            norm_text = source.normalized(text)
            actor = str(raw_ev.actor or "unknown")
            t_start = int(raw_ev.t_start)
            obs = ("message", t_start, raw_sid, actor, norm_text)
            seen_counts[source_id] += 1
            prior_obs = seen_obs.get(source_id)
            if prior_obs is not None:
                if prior_obs != obs:
                    conflicting_ids.add(source_id)
                continue
            seen_obs[source_id] = obs

            platform_id = None
            if ctx.get("id_kind") == "platform_id":
                prefix = f"wechat:{raw_sid}:"
                if source_id.startswith(prefix):
                    maybe_pid = source_id[len(prefix) :]
                    if REF_ID_RE.fullmatch(maybe_pid):
                        platform_id = maybe_pid

            event_dict = _build_local_event(raw_ev, display_name, device_id)
            cand = Candidate(
                source_id=source_id,
                session_id=raw_sid,
                session_name=display_name,
                platform_id=platform_id,
                is_group=bool(ctx.get("is_group", False)),
                actor=actor,
                self_sent=(actor == "self"),
                t_start=t_start,
                normalized_text=norm_text,
                observation=obs,
                event=event_dict,
                file_index=file_idx,
            )
            staged.append((cand, session_ids))

    timestamps = [c.t_start for c, _ in staged if c.source_id not in conflicting_ids]
    history = ArchiveHistory(root, db, policy, timestamps)
    for cand, _ in staged:
        if cand.source_id not in conflicting_ids:
            history.register_batch_session(cand.session_id, cand.session_name)

    eligible: list[Candidate] = []
    for cand, session_ids in staged:
        if cand.source_id in conflicting_ids:
            counts["conflict"] += seen_counts[cand.source_id]
            continue
        if seen_counts[cand.source_id] > 1:
            counts["duplicate_in_batch"] += seen_counts[cand.source_id] - 1
        verdict = history.classify(db, cand, session_ids, batch_recalled_ids, batch_recalled_targets)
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
        restore._save_receipt(receipt_path, token)
    except (ValueError, OSError):
        raise LocalArchiveError("invalid_receipt", "Cannot write protected undo receipt.") from None

    inserted: set[str] = set()
    with closing(HubStore(root)) as store:
        for cand in eligible:
            _verify_same_state(root, db_identity, policy, scan)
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
                if result.get("status") != "created":
                    raise LocalArchiveError("conflict", "Unexpected non-create ingest receipt.")
                stored_privacy = (result.get("event") or {}).get("privacy") or {}
                if (
                    stored_privacy.get("tier") != "local_only"
                    or stored_privacy.get("locked") is not True
                    or stored_privacy.get("device_bound") is not True
                ):
                    raise LocalArchiveError("state_changed", "Privacy invariant check failed.")
                inserted.add(cand.source_id)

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
