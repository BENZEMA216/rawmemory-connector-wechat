#!/usr/bin/env python3
"""Trigger local inbox sync and provide field-level helpers for WeChat export readers.

The sync action only receives a receipt. The Hub's chat collector owns file selection,
archive parsing and ingestion. Decode a file before parsing rows, then clean each
message field separately so CSV delimiters, JSON escaping and paths are untouched.
"""
from __future__ import annotations

import argparse
import codecs
import errno
import html
import json
import os
import re
import secrets
import stat
import sys
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from pathlib import Path

CANONICAL_CONFIG_RELPATH = "plugin_configs/rawmemory-connector-wechat.json"
LEGACY_CONFIG_RELPATH = "inbox/chat/chat_allowlist.json"
_CANONICAL_CONFIG_PARTS = ("plugin_configs", "rawmemory-connector-wechat.json")
_LEGACY_CONFIG_PARTS = ("inbox", "chat", "chat_allowlist.json")
MAX_CONFIG_BYTES = 4 * 1024 * 1024
_VALID_TIERS = frozenset({"local_only", "redacted", "shareable"})
_BOOL_CONFIG_KEYS = (
    "ambient_ocr_enabled",
    "ocr_capture_all_local_only",
    "ambient_notif_enabled",
    "notif_capture_all_local_only",
    "group_recall_enabled",
    "sidebar_previews_enabled",
    "notification_catchup_enabled",
    "enable_clipboard_bridge",
    "capture_moments_enabled",
    "capture_articles_enabled",
    "articles_default_shareable",
    "capture_favorites_enabled",
    "capture_channels_enabled",
    "capture_miniprogram_enabled",
)
_LIST_CONFIG_KEYS = (
    "allow_sessions",
    "ambient_watch_titles",
    "ambient_exclude_titles",
    "self_names",
    "watch_dirs",
    "local_archive_dirs",
)
_DICT_CONFIG_KEYS = (
    "session_tiers",
    "session_aliases",
    "project_map",
    "session_display_names",
)


def default_plugin_config() -> dict:
    """Return fresh-install defaults aligned with manifest.json settings_schema."""
    return {
        "allow_sessions": [],
        "default_allowed_tier": "shareable",
        "session_tiers": {},
        "project_map": {},
        "self_names": [],
        "watch_dirs": [],
        "local_archive_dirs": [],
        "group_recall_enabled": False,
        "sidebar_previews_enabled": False,
        "notification_catchup_enabled": False,
        "ambient_ocr_enabled": True,
        "ocr_capture_all_local_only": False,
        "ambient_notif_enabled": True,
        "notif_capture_all_local_only": False,
        "ambient_watch_titles": [],
        "ambient_exclude_titles": [],
        "capture_moments_enabled": True,
        "capture_articles_enabled": True,
        "articles_default_shareable": False,
        "capture_favorites_enabled": True,
        "capture_channels_enabled": False,
        "capture_miniprogram_enabled": False,
        "session_aliases": {},
        "session_display_names": {},
    }


def fail_closed_plugin_config() -> dict:
    """Return fail-closed defaults when config is malformed, non-list, or unsafe."""
    cfg = default_plugin_config()
    cfg["default_allowed_tier"] = "local_only"
    for key in _BOOL_CONFIG_KEYS:
        if key in cfg:
            cfg[key] = False
    return cfg


_TIER_STRICTNESS = {"shareable": 0, "redacted": 1, "local_only": 2}
_OPTIONAL_HUB_BOOL_KEYS = ("ocr_capture_all", "notif_capture_all")


def validate_plugin_config(data: object) -> bool:
    """Strictly validate plugin config JSON object; reject non-list allowlists and bad types."""
    if not isinstance(data, dict):
        return False
    if data.get("config_error"):
        return False
    if "default_allowed_tier" in data:
        tier = data["default_allowed_tier"]
        if not isinstance(tier, str) or tier not in _VALID_TIERS:
            return False
    for key in (*_BOOL_CONFIG_KEYS, *_OPTIONAL_HUB_BOOL_KEYS):
        if key in data and type(data[key]) is not bool:
            return False
    for key in (*_LIST_CONFIG_KEYS, "exclude_sessions"):
        if key in data:
            val = data[key]
            if not isinstance(val, list) or not all(isinstance(item, str) for item in val):
                return False
    for key in _DICT_CONFIG_KEYS:
        if key in data:
            val = data[key]
            if not isinstance(val, dict) or not all(
                isinstance(k, str) and isinstance(v, str) for k, v in val.items()
            ):
                return False
    return "session_tiers" not in data or all(v in _VALID_TIERS for v in data["session_tiers"].values())


def _reject_json_constant(token: str) -> None:
    raise ValueError(f"Unsupported JSON constant: {token}")


def _inspect_relative_file(root: Path, parts: tuple[str, ...]) -> tuple[str, Path | None]:
    cur = root
    for idx, part in enumerate(parts):
        cur = cur / part
        try:
            st = os.lstat(cur)
        except OSError as exc:
            return ("missing", None) if exc.errno == errno.ENOENT else ("unsafe", None)
        mode = st.st_mode
        if stat.S_ISLNK(mode):
            return ("unsafe", None)
        if idx < len(parts) - 1:
            if not stat.S_ISDIR(mode):
                return ("unsafe", None)
        else:
            if not stat.S_ISREG(mode) or st.st_size < 0 or st.st_size > MAX_CONFIG_BYTES:
                return ("unsafe", None)
            return ("file", cur)
    return ("unsafe", None)


def _read_regular_file_safely(path: Path) -> bytes | None:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_size < 0 or st.st_size > MAX_CONFIG_BYTES:
            return None
        chunks: list[bytes] = []
        total = 0
        while True:
            chunk = os.read(fd, 16384)
            if not chunk:
                break
            total += len(chunk)
            if total > MAX_CONFIG_BYTES:
                return None
            chunks.append(chunk)
        return b"".join(chunks)
    except OSError:
        return None
    finally:
        os.close(fd)


def _normalize_plugin_config(data: dict) -> dict:
    cfg = default_plugin_config()
    cfg["default_allowed_tier"] = data.get("default_allowed_tier", "shareable")
    for key in _BOOL_CONFIG_KEYS:
        if key in cfg and key in data:
            cfg[key] = data[key]
    # Workbench's earlier spelling. A deliberate current-mode False takes precedence.
    for alias in _OPTIONAL_HUB_BOOL_KEYS:
        canonical = alias + "_local_only"
        if alias in data and canonical not in data:
            cfg[canonical] = data[alias]
    for key in _LIST_CONFIG_KEYS:
        if key in data:
            cfg[key] = [item.strip() for item in data[key] if item.strip()]
    for key in _DICT_CONFIG_KEYS:
        if key in data:
            cfg[key] = {k.strip(): v.strip() for k, v in data[key].items() if k.strip() and v.strip()}
    return cfg


def _decode_validated_config_raw(raw_bytes: bytes) -> dict | None:
    try:
        decoded = json.loads(raw_bytes.decode("utf-8"), parse_constant=_reject_json_constant)
    except (UnicodeDecodeError, ValueError):
        return None
    if not validate_plugin_config(decoded):
        return None
    return decoded


def _parse_validated_config(raw_bytes: bytes) -> dict | None:
    decoded = _decode_validated_config_raw(raw_bytes)
    return _normalize_plugin_config(decoded) if decoded is not None else None


def _load_raw_config_file(root: Path, parts: tuple[str, ...]) -> tuple[str, dict | None, bytes | None]:
    status, path = _inspect_relative_file(root, parts)
    if status == "missing":
        return ("missing", None, None)
    if status != "file" or path is None:
        return ("invalid", None, None)
    raw_bytes = _read_regular_file_safely(path)
    if raw_bytes is None:
        return ("invalid", None, None)
    decoded = _decode_validated_config_raw(raw_bytes)
    if decoded is None:
        return ("invalid", None, None)
    return ("valid", decoded, raw_bytes)


def _atomic_migrate_if_absent(root: Path, raw_bytes: bytes) -> str:
    config_dir = root / _CANONICAL_CONFIG_PARTS[0]
    try:
        st = os.lstat(config_dir)
    except OSError as exc:
        if exc.errno != errno.ENOENT:
            return "unsafe"
        try:
            os.mkdir(config_dir, 0o700)
        except FileExistsError:
            pass
        except OSError:
            return "skipped"
        try:
            st = os.lstat(config_dir)
        except OSError:
            return "unsafe"
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return "unsafe"

    canonical = config_dir / _CANONICAL_CONFIG_PARTS[1]
    tmp_path = config_dir / f".{canonical.name}.{secrets.token_hex(8)}.tmp"
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_CLOEXEC", 0)
    try:
        fd = os.open(tmp_path, flags, 0o600)
    except OSError:
        return "skipped"
    try:
        try:
            view = memoryview(raw_bytes)
            written = 0
            while written < len(view):
                n = os.write(fd, view[written:])
                if n <= 0:
                    return "skipped"
                written += n
            os.fchmod(fd, 0o600)
            os.fsync(fd)
        finally:
            os.close(fd)
        try:
            os.link(tmp_path, canonical)
            return "migrated"
        except FileExistsError:
            return "already_exists"
        except OSError:
            return "skipped"
    except OSError:
        return "skipped"
    finally:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass


def load_plugin_config(data_dir: Path | str, *, migrate: bool = True) -> dict:
    """Load canonical plugin config with fail-closed backward-compatible legacy migration.

    Prefers `plugin_configs/rawmemory-connector-wechat.json`. When absent and legacy
    `inbox/chat/chat_allowlist.json` exists and passes strict schema validation, copies
    it atomically to the canonical path without clobbering. Malformed or unsafe files
    always fail closed without creating or overwriting config files.
    """
    root = Path(data_dir).expanduser()
    c_status, c_raw, _ = _load_raw_config_file(root, _CANONICAL_CONFIG_PARTS)
    if c_status == "invalid":
        return fail_closed_plugin_config()
    if c_status == "valid" and c_raw is not None:
        return _normalize_plugin_config(c_raw)

    l_status, l_raw, l_bytes = _load_raw_config_file(root, _LEGACY_CONFIG_PARTS)
    if l_status == "missing":
        return default_plugin_config()
    if l_status == "invalid" or l_raw is None or l_bytes is None:
        return fail_closed_plugin_config()
    # A marker in the shared inbox cannot opt this plugin in to a new input.
    supplements = {"group_recall_enabled", "notification_catchup_enabled", "sidebar_previews_enabled", "local_archive_dirs"}
    if supplements.intersection(l_raw):
        l_raw = {k: v for k, v in l_raw.items() if k not in supplements}
        l_bytes = json.dumps(l_raw, ensure_ascii=False).encode("utf-8")
    if migrate:
        outcome = _atomic_migrate_if_absent(root, l_bytes)
        if outcome == "already_exists":
            return load_plugin_config(root, migrate=False)
        if outcome == "unsafe":
            return fail_closed_plugin_config()
    return _normalize_plugin_config(l_raw)


def _normalize_watch_dir_key(raw: str) -> str:
    return os.path.normpath(os.path.expanduser(raw.strip()))


def _watch_dir_set(items: list[str]) -> frozenset[str]:
    return frozenset(_normalize_watch_dir_key(item) for item in items if item.strip())


def _self_name_set(items: list[str]) -> frozenset[str]:
    return frozenset(item.strip().casefold() for item in items if item.strip())


def _is_accessible_watch_dir(raw_path: str) -> bool:
    """Return True only for an existing, readable, non-symlink absolute directory."""
    cleaned = raw_path.strip()
    if not cleaned or "\x00" in cleaned:
        return False
    expanded = os.path.normpath(os.path.expanduser(cleaned))
    if not os.path.isabs(expanded):
        return False
    flags = (
        os.O_RDONLY
        | getattr(os, "O_DIRECTORY", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    try:
        fd = os.open(expanded, flags)
    except OSError:
        return False
    try:
        st = os.fstat(fd)
        if not stat.S_ISDIR(st.st_mode):
            return False
    except OSError:
        return False
    finally:
        os.close(fd)
    return os.access(expanded, os.R_OK | os.X_OK)


def _canonical_has_unapplied_restrictions(canonical_raw: dict, legacy_raw: dict) -> bool:
    """Return True when canonical defines stricter chat restrictions absent from legacy."""
    c_default = canonical_raw.get("default_allowed_tier", "shareable")
    l_default = legacy_raw.get("default_allowed_tier", "shareable")
    if _TIER_STRICTNESS[c_default] > _TIER_STRICTNESS[l_default]:
        return True
    c_excl = {x.strip().casefold() for x in canonical_raw.get("exclude_sessions", []) if x.strip()}
    l_excl = {x.strip().casefold() for x in legacy_raw.get("exclude_sessions", []) if x.strip()}
    if c_excl - l_excl:
        return True
    c_tiers = {
        k.strip().casefold(): v
        for k, v in canonical_raw.get("session_tiers", {}).items()
        if k.strip()
    }
    l_tiers = {
        k.strip().casefold(): v
        for k, v in legacy_raw.get("session_tiers", {}).items()
        if k.strip()
    }
    for sid, c_tier in c_tiers.items():
        if c_tier != "shareable" and sid not in l_excl:
            l_tier = l_tiers.get(sid, "shareable")
            if _TIER_STRICTNESS[c_tier] > _TIER_STRICTNESS[l_tier]:
                return True
    c_allow = {x.strip().casefold() for x in canonical_raw.get("allow_sessions", []) if x.strip()}
    l_allow = {x.strip().casefold() for x in legacy_raw.get("allow_sessions", []) if x.strip()}
    if c_default != "shareable":
        for sid in c_allow:
            if sid in c_tiers or sid in l_excl:
                continue
            l_eff = l_tiers.get(sid, l_default if sid in l_allow else "shareable")
            if _TIER_STRICTNESS[c_default] > _TIER_STRICTNESS[l_eff]:
                return True
    has_canon_restriction = bool(
        c_excl or any(t != "shareable" for t in c_tiers.values()) or c_default != "shareable"
    )
    if has_canon_restriction:
        c_aliases = {
            k.strip().casefold(): v.strip().casefold()
            for k, v in canonical_raw.get("session_aliases", {}).items()
            if k.strip() and v.strip()
        }
        l_aliases = {
            k.strip().casefold(): v.strip().casefold()
            for k, v in legacy_raw.get("session_aliases", {}).items()
            if k.strip() and v.strip()
        }
        if any(l_aliases.get(k) != v for k, v in c_aliases.items()):
            return True
    return False


def inspect_inbox_sync_scope(data_dir: Path | str, *, migrate: bool = True) -> dict:
    """Validate canonical/legacy archive config alignment and watch_dirs before Hub sync.

    Never writes to legacy `chat_allowlist.json` and never emits paths or raw diagnostics.
    """
    raw_dir = str(data_dir).strip()
    if not raw_dir or "\x00" in raw_dir:
        return {"ok": False, "reason": "invalid_config", "note": "本地数据目录配置无效，已暂停扫描。"}
    root_str = os.path.normpath(os.path.expanduser(raw_dir))
    try:
        st = os.lstat(root_str)
    except OSError:
        return {"ok": False, "reason": "invalid_config", "note": "本地数据目录不可用，已暂停扫描。"}
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return {"ok": False, "reason": "invalid_config", "note": "本地数据目录不可用，已暂停扫描。"}
    root = Path(root_str)

    c_status, c_raw, _ = _load_raw_config_file(root, _CANONICAL_CONFIG_PARTS)
    if c_status == "invalid":
        return {"ok": False, "reason": "invalid_config", "note": "本地聊天配置无效或不可读，已暂停扫描，请先修复配置。"}
    l_status, l_raw, l_bytes = _load_raw_config_file(root, _LEGACY_CONFIG_PARTS)
    if l_status == "invalid":
        return {"ok": False, "reason": "invalid_config", "note": "本地收件箱配置无效或不可读，已暂停扫描，请先修复配置。"}

    if c_status == "missing" and l_status == "valid" and l_raw is not None and l_bytes is not None and migrate:
        outcome = _atomic_migrate_if_absent(root, l_bytes)
        if outcome == "unsafe":
            return {"ok": False, "reason": "invalid_config", "note": "本地聊天配置目录异常，已暂停扫描。"}
        if outcome == "already_exists":
            c_status, c_raw, _ = _load_raw_config_file(root, _CANONICAL_CONFIG_PARTS)
            if c_status != "valid":
                return {"ok": False, "reason": "invalid_config", "note": "本地聊天配置无效或不可读，已暂停扫描，请先修复配置。"}
        elif outcome == "migrated":
            c_status, c_raw = "valid", l_raw

    if c_status == "valid" and c_raw is not None:
        c_cfg = _normalize_plugin_config(c_raw)
        l_effective_raw = l_raw if (l_status == "valid" and l_raw is not None) else {}
        l_cfg = _normalize_plugin_config(l_effective_raw) if l_effective_raw else default_plugin_config()
        if (
            _watch_dir_set(c_cfg["watch_dirs"]) != _watch_dir_set(l_cfg["watch_dirs"])
            or _self_name_set(c_cfg["self_names"]) != _self_name_set(l_cfg["self_names"])
            or _canonical_has_unapplied_restrictions(c_raw, l_effective_raw)
        ):
            return {
                "ok": False,
                "reason": "config_drift",
                "note": "插件目录或归属配置与本地收件箱配置不一致，已暂停扫描，请先同步两边配置后再试。",
            }
        effective_watch_dirs = c_cfg["watch_dirs"]
    elif l_status == "valid" and l_raw is not None:
        effective_watch_dirs = _normalize_plugin_config(l_raw)["watch_dirs"]
    else:
        effective_watch_dirs = []

    unique_dirs = sorted(_watch_dir_set(effective_watch_dirs))
    unavailable = sum(1 for item in unique_dirs if not _is_accessible_watch_dir(item))
    return {"ok": True, "reason": "ok", "unavailable_watch_dirs": unavailable}


def decode_export(data: bytes) -> str:
    """Decode a selected export without mistaking BOM-less GBK for UTF-16."""
    try:
        return data.decode("utf-8-sig")
    except UnicodeDecodeError:
        pass
    if data.startswith((codecs.BOM_UTF16_LE, codecs.BOM_UTF16_BE)):
        return data.decode("utf-16", errors="replace")
    try:
        return data.decode("gb18030")
    except UnicodeDecodeError:
        return data.decode("utf-8", errors="replace")


_HIDDEN = re.compile(
    r"[\x00-\x08\x0b-\x1f\x7f\ufffd\ufeff\u200b\u200e\u200f\u202a-\u202e\u2066-\u2069\ue000-\uf8ff]"
)
_ENTITY = re.compile(r"&(?:amp|lt|gt|quot|apos|nbsp|#[0-9]{1,10}|#[xX][0-9a-fA-F]{1,8});")
# An isolated tag in prose is not an envelope. Attributes and known child
# elements also identify truncated cards, which must not leak as raw markup.
_ENVELOPE = re.compile(r"""
    \A(?:[\w.@-]+:[ \t]*\n\s*)?(?:<\?xml\b[^>]*\?>\s*)?
    (?P<xml>
        (?:<!\s*(?:DOCTYPE|ENTITY)\b.*?)?
        <(?P<root>(?:[\w.-]+:)?(?:sysmsg|revokemsg|pat|appmsg|msg))
        (?:
            \s*/>\Z
          | \s*>.*</(?P=root)\s*>\Z
          | \s+[\w:.-]+\s*=
          | \s*>\s*<(?:[\w.-]+:)?(?:appmsg|sysmsg|revokemsg|pat|title|des|url|img|voicemsg|videomsg|emoji)\b
        )
    )
""", re.IGNORECASE | re.DOTALL | re.VERBOSE)
_MARKUP = re.compile(r"<[/!?a-zA-Z][^>]*>")


def _clean_chars(text: str, title: bool = False) -> str:
    if title:
        text = re.sub(r"\s", " ", text)
    chars = []
    keep_marks = False
    for char in _HIDDEN.sub("", text):
        if unicodedata.category(char) == "Mn":
            if not keep_marks and not ("\ufe00" <= char <= "\ufe0f"):
                continue
        else:
            keep_marks = char.isalpha() and not unicodedata.name(char, "").startswith("CJK ")
        chars.append(char)
    cleaned = "".join(chars)
    return " ".join(cleaned.split()) if title else cleaned.strip()


def sanitize_text(text: str, *, title: bool = False) -> str:
    """Clean a plain field, including numeric entities that hide control characters."""
    # html.unescape alone also consumes prefixes of URL parameters such as "&copy=1".
    return _clean_chars(_ENTITY.sub(lambda m: html.unescape(m[0]), text), title)


_PLAIN_RECALL = re.compile(
    r'^(?:(?P<zh_actor>[^"\n]{1,40})\s*撤回了一条消息|"[^"\n]{1,40}"\s*撤回了一条消息|'
    r'“[^”\n]{1,40}”\s*撤回了一条消息|(?P<en_actor>[A-Za-z0-9._ -]{1,40})\s+recalled a message)(?:\s*(?:重新编辑|Re-edit))?$',
    re.IGNORECASE,
)


def _plain_recall_actor(raw: str) -> str:
    """Return recall actor for a single-line plain-text recall notice, or empty string."""
    cleaned = sanitize_text(raw)
    if not cleaned or len(cleaned.splitlines()) != 1:
        return ""
    if not _PLAIN_RECALL.match(cleaned):
        return ""
    actor_raw = re.sub(r"\s*(?:重新编辑|Re-edit)$", "", cleaned, flags=re.IGNORECASE)
    actor_raw = re.sub(r"(?:撤回了一条消息|recalled a message)$", "", actor_raw, flags=re.IGNORECASE).strip(" \"'“”「」")
    return "self" if actor_raw.lower() in {"你", "you"} else (actor_raw or "unknown")


def clean_message(text: str) -> str:
    """Return plain message text or whitelisted link fields. Empty means skip the row."""
    raw = _HIDDEN.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    if _plain_recall_actor(raw):
        return ""
    envelope = _ENVELOPE.match(raw)
    if not envelope:
        text = sanitize_text(text)
        envelope = _ENVELOPE.match(text)
        if not envelope:
            return text

    # Strip the optional sender and XML declaration before parsing the full root.
    text = envelope.string[envelope.start("xml"):]
    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)\b", text, re.IGNORECASE):
        return ""
    # WeChat exports contain both bare '&' in URLs and escaped fields. Preserve the
    # text until field cleanup so XML text and CDATA get exactly one decoding pass.
    text = re.sub(r"<!\[CDATA\[.*?\]\]>|&", lambda m: "&amp;" if m[0] == "&" else m[0], text, flags=re.DOTALL)
    try:
        root = ET.fromstring(text)
    except ET.ParseError:
        return ""
    for node in root.iter():
        node.tag = node.tag.rsplit("}", 1)[-1].lower()
        if node.tag in {"sysmsg", "revokemsg", "pat"}:
            return ""
    if root.tag not in {"msg", "appmsg"}:
        return ""
    card = root.find(".//appmsg")
    if card is None:
        card = root
    fields = []
    for key in ("title", "des", "url"):
        field = card.find(key)
        if field is None:
            continue
        value = sanitize_text("".join(field.itertext()), title=key == "title")
        if value and not _MARKUP.search(value):
            fields.append(value)
    return "\n".join(fields)


def _message_reference(node):
    """Accept only one unambiguous direct message ID, never an actor or nested ID."""
    references = set()
    for field in node:
        if not field.tag.endswith("id"):
            continue
        value = (field.text or "").strip()
        if (field.tag not in {"messageid", "message_id", "msgid", "newmsgid", "svrid"}
                or len(field) or not re.fullmatch(r"[A-Za-z0-9_-]{1,120}", value) or value == "0"):
            return ""
        references.add(value)
    return references.pop() if len(references) == 1 else ""


def _unsigned(value):
    return int(value) if re.fullmatch(r"[0-9]{1,18}", value or "") else None


def parse_message_metadata(text: str) -> dict:
    """Extract structured reply/quote, recall, and attachment metadata from WeChat XML or plain exports.

    Returns privacy-safe metadata only (never raw binary blobs or local filesystem paths).
    """
    meta = {"recalled": False, "is_reply": False, "attachments": []}
    raw = _HIDDEN.sub("", text.replace("\r\n", "\n").replace("\r", "\n")).strip()
    if not raw:
        return meta

    actor = _plain_recall_actor(raw)
    if actor:
        meta.update(recalled=True, recall_actor=actor)
        return meta

    envelope = _ENVELOPE.match(raw)
    if not envelope:
        unescaped = sanitize_text(text)
        envelope = _ENVELOPE.match(unescaped)
    if not envelope:
        return meta

    xml_text = envelope.string[envelope.start("xml"):]
    if re.search(r"<!\s*(?:DOCTYPE|ENTITY)\b", xml_text, re.IGNORECASE):
        return meta
    xml_text = re.sub(r"<!\[CDATA\[.*?\]\]>|&", lambda m: "&amp;" if m[0] == "&" else m[0], xml_text, flags=re.DOTALL)
    try:
        root = ET.fromstring(xml_text)
    except ET.ParseError:
        return meta

    for node in root.iter():
        node.tag = node.tag.rsplit("}", 1)[-1].lower()

    revoke = root if root.tag == "revokemsg" else root.find(".//revokemsg")
    if revoke is not None:
        meta["recalled"] = True
        direct = root is revoke or (root.tag == "sysmsg" and revoke in list(root))
        new_id = _message_reference(revoke) if direct and list(root.iter("revokemsg")) == [revoke] else ""
        replace_txt = sanitize_text("".join(revoke.find("replacemsg").itertext() if revoke.find("replacemsg") is not None else []), title=True)
        if new_id:
            meta["recalled_source_id"] = new_id
        if replace_txt:
            meta["recall_notice"] = replace_txt
        return meta

    card = root.find(".//appmsg")
    if card is None and root.tag == "appmsg":
        card = root
    if card is not None:
        msg_type = sanitize_text("".join(card.find("type").itertext()), title=True) if card.find("type") is not None else ""
        refer = card.find("refermsg")
        if refer is not None and list(root.iter("refermsg")) == [refer]:
            ref_sender = sanitize_text("".join(refer.find("displayname").itertext()), title=True) if refer.find("displayname") is not None else ""
            ref_content = sanitize_text("".join(refer.find("content").itertext())) if refer.find("content") is not None else ""
            ref_svrid = _message_reference(refer)
            if ref_sender or ref_content or ref_svrid:
                meta["is_reply"] = True
                if ref_svrid:
                    meta["reply_to_id"] = ref_svrid
                if ref_sender:
                    meta["reply_to_sender"] = ref_sender
                has_id = any(field.tag.endswith("id") for field in refer.iter())
                if not has_id and ref_content and not _MARKUP.search(ref_content):
                    meta["reply_to_preview"] = ref_content[:200]
        appattach = card.find("appattach")
        raw_ext = sanitize_text("".join(appattach.find("fileext").itertext()), title=True).lower() if (appattach is not None and appattach.find("fileext") is not None) else ""
        size_val = None
        if appattach is not None and appattach.find("totallen") is not None:
            raw_len = sanitize_text("".join(appattach.find("totallen").itertext()), title=True)
            size_val = _unsigned(raw_len)
        is_file_card = msg_type == "6" or (
            msg_type not in {"5", "57"}
            and appattach is not None
            and (bool(raw_ext) or (size_val is not None and size_val > 0))
        )
        if is_file_card:
            raw_title = sanitize_text("".join(card.find("title").itertext()), title=True) if card.find("title") is not None else ""
            base_name = raw_title.replace("\\", "/").rsplit("/", 1)[-1].strip()
            ext = raw_ext
            if not ext and "." in base_name:
                ext = base_name.rsplit(".", 1)[-1].lower()
            if not re.fullmatch(r"[a-z0-9_-]{1,16}", ext):
                ext = ""
            if base_name:
                att = {"name": base_name[:120], "ext": ext[:16], "media_type": "file"}
                if size_val is not None and size_val > 0:
                    att["byte_size"] = size_val
                meta["attachments"].append(att)

    for tag, mtype in (("img", "image"), ("voicemsg", "audio"), ("videomsg", "video")):
        node = root.find(f".//{tag}")
        if node is not None:
            att = {"name": f"[{mtype}]", "ext": "", "media_type": mtype}
            raw_len = node.attrib.get("length") or node.attrib.get("hdlength") or ""
            length = _unsigned(raw_len)
            voice_ms = _unsigned(node.attrib.get("voicelength"))
            seconds = _unsigned(node.attrib.get("playlength"))
            if length is not None:
                att["byte_size"] = length
            if voice_ms is not None:
                att["duration_ms"] = voice_ms
            elif seconds is not None and seconds < 10**15:
                att["duration_ms"] = seconds * 1000
            meta["attachments"].append(att)
    return meta


def normalize_export_message(text: str) -> dict:
    """Normalize a single exported WeChat message into cleaned text + structured metadata.

    Combines `clean_message()` and `parse_message_metadata()` so local export readers and
    `--normalize-export` CLI invocations consume one unified, privacy-safe field contract.
    """
    cleaned = clean_message(text)
    meta = parse_message_metadata(text)
    return {
        "text": cleaned,
        **meta,
    }


class LocalOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def summary(payload, *, unavailable_watch_dirs: int = 0):
    """Translate a collector report to a minimal, privacy-safe action receipt."""
    report = payload.get("report") if isinstance(payload, dict) else None
    if not isinstance(report, dict) or report.get("collector") != "chat":
        return {"status": "error", "notes": ["invalid_receipt"]}
    required = ("created", "updated", "existing", "events_emitted")
    if report.get("status") == "ok" and not all(key in report for key in required):
        return {"status": "error", "notes": ["missing_counts"]}
    fields = (*required, "spooled", "skipped_errors", "deleted_skipped")
    if any(type(report.get(k, 0)) is not int or report.get(k, 0) < 0 for k in fields):
        return {"status": "error", "notes": ["invalid_counts"]}
    counts = {k: report.get(k, 0) for k in ("created", "updated", "existing")}
    result = {"status": "ok", "ingest": counts}
    if report.get("status") == "error":
        result.update(status="error", notes=["本地解析失败，请检查收件箱和归档格式。"])
    elif report.get("status") == "unconfigured":
        result.update(status="degraded", notes=["请先在本机创建收件箱并放入已选定的导出文件。"])
    elif (report.get("status") != "ok" or report.get("spooled")
          or report["events_emitted"] != sum(counts.values()) + report.get("deleted_skipped", 0)
          or report.get("skipped_errors") or report.get("errors")):
        result.update(status="degraded", notes=["本次未能完整导入，请检查收件箱并重试。"])
    if type(unavailable_watch_dirs) is int and unavailable_watch_dirs > 0:
        missing_note = f"有 {unavailable_watch_dirs} 个已选本地导出目录不存在或不可访问，其余可用收件箱已照常检查。"
        if result["status"] == "ok":
            result["status"] = "degraded"
            result["notes"] = [missing_note]
        elif result["status"] == "degraded" and report.get("status") == "unconfigured":
            result["notes"] = [missing_note]
        else:
            result.setdefault("notes", []).append(missing_note)
    return result


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--endpoint", default="http://127.0.0.1:8765")
    parser.add_argument("--data-dir", default=None)
    parser.add_argument(
        "--normalize-export",
        action="store_true",
        help="Read one raw export message from stdin and emit cleaned text + reply/recall/attachment metadata JSON.",
    )
    args = parser.parse_args()
    if args.normalize_export:
        size_limit = 1024 * 1024
        raw_bytes = sys.stdin.buffer.read(size_limit + 1)
        if len(raw_bytes) > size_limit:
            parser.error("A single export message may contain at most 1 MiB")
        normalized = normalize_export_message(decode_export(raw_bytes))
        print(json.dumps(normalized, ensure_ascii=False))
        return
    try:
        parsed = urllib.parse.urlsplit(args.endpoint)
        allowed = (
            parsed.scheme in ("http", "https") and parsed.hostname in ("127.0.0.1", "localhost", "::1")
            and parsed.path in ("", "/") and not parsed.query and not parsed.fragment
            and parsed.username is None and parsed.password is None and parsed.port != 0
            and not re.search(r"[\s\x00-\x1f\x7f?#]", args.endpoint)
        )
    except ValueError:
        allowed = False
    if not allowed:
        parser.error("A loopback Workbench endpoint is required")
    unavailable_watch_dirs = 0
    data_dir_arg = args.data_dir if args.data_dir is not None else os.environ.get("RAW_MEMORY_DATA_DIR")
    if data_dir_arg is not None and (args.data_dir is not None or data_dir_arg != ""):
        scope = inspect_inbox_sync_scope(data_dir_arg, migrate=True)
        if not scope["ok"]:
            print(json.dumps({"status": "error", "notes": [scope["note"]]}, ensure_ascii=False))
            return
        unavailable_watch_dirs = scope["unavailable_watch_dirs"]
    url = args.endpoint.rstrip("/") + "/api/channels/sync"
    req = urllib.request.Request(
        url,
        data=json.dumps({"collector": "chat"}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    client = urllib.request.build_opener(urllib.request.ProxyHandler({}), LocalOnly())
    try:
        with client.open(req, timeout=25) as resp:
            result = summary(
                json.loads(resp.read(1024 * 1024)),
                unavailable_watch_dirs=unavailable_watch_dirs,
            )
    except urllib.error.HTTPError as exc:
        exc.close()
        result = {"status": "error", "notes": [f"Workbench HTTP {exc.code}"]}
    except (OSError, ValueError):
        result = {"status": "error", "notes": ["无法取得本地收件箱回执。"]}
    # Do not print per-file errors, local paths or raw collector messages.
    print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    main()
