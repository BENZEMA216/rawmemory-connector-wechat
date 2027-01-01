"""Bounded one-cycle automatic catch-up for retained ordinary WeChat notifications.

Invoked by the connector lifecycle using the installed Raw Memory Hub Python (-IB).
Reuses the guarded maintenance preview, apply, and undo mechanics with strict
canonical opt-in, bounded age and batch caps, nonblocking single-writer locking,
private undo receipts, and zero PII or token output.
"""

from __future__ import annotations

import argparse
import errno
import fcntl
import json
import os
import secrets
import sqlite3
import stat
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path

from context_collectors.capture_audit import _read_index
from context_hub.models import now_ms

sys.path.insert(0, str(Path(__file__).resolve().parent))
import notification_source as source
import restore_notifications as restore

SCHEMA_VERSION = 1
MIN_AGE_MS = 60_000
MAX_AGE_MS = 7 * 24 * 60 * 60 * 1000
MAX_ADDITIONS_PER_RUN = 32
CATCHUP_PARTS = ("plugin_state", source.PLUGIN, "catchup")
OK_EXIT_STATUSES = frozenset({"ok", "unchanged", "disabled", "paused", "busy"})
_CLASSIFY_KEYS = (
    "recorded",
    "withdrawn",
    "excluded",
    "ambiguous",
    "possible_duplicate",
    "prior_banner",
    "archive_only",
    "system",
    "placeholder",
    "protected",
    "unsupported",
)
_POLICY_ERROR_MAP = {
    "personal_mode_off": ("disabled", "personal_mode_off"),
    "plugin_disabled": ("disabled", "plugin_disabled"),
    "canonical_config_missing": ("disabled", "canonical_config_missing"),
    "catchup_disabled": ("disabled", "catchup_disabled"),
    "broad_notifications_disabled": ("disabled", "broad_notifications_disabled"),
    "chat_unavailable": ("disabled", "chat_unavailable"),
    "paused": ("paused", "paused"),
    "config_invalid": ("config_invalid", "config_invalid"),
    "unsafe_file": ("config_invalid", "config_unsafe"),
}
_SOURCE_ERROR_MAP = {
    "unsafe_file": ("source_unavailable", "notification_db_unsafe"),
    "unstable_db": ("source_unavailable", "notification_db_unstable"),
    "source_schema": ("source_unavailable", "notification_db_schema"),
    "source_replaced": ("source_unavailable", "notification_db_replaced"),
}
_HUB_ERROR_MAP = {
    "hub_unsafe": ("hub_unavailable", "hub_unsafe"),
    "unsafe_file": ("hub_unavailable", "hub_unsafe"),
    "unstable_db": ("hub_unavailable", "hub_unstable"),
    "hub_changed": ("hub_unavailable", "hub_changed"),
    "hub_error": ("hub_unavailable", "hub_error"),
}
_SQLITE_ACCESS_CODES = frozenset(
    code
    for name in ("SQLITE_PERM", "SQLITE_AUTH")
    if isinstance(code := getattr(sqlite3, name, None), int)
)


class _LockBusy(Exception):
    pass


def exit_code(result: dict) -> int:
    return 0 if result.get("status") in OK_EXIT_STATUSES else 1


def _catchup_result(
    status: str,
    reason: str,
    *,
    fast_path: bool = False,
    receipt_written: bool = False,
    scanned: int = 0,
    in_window: int = 0,
    too_recent: int = 0,
    too_old: int = 0,
    eligible: int = 0,
    selected: int = 0,
    deferred: int = 0,
    created: int = 0,
    summary: dict | None = None,
    decode_unsupported: int = 0,
) -> dict:
    out = {
        "schema_version": SCHEMA_VERSION,
        "mode": "catchup",
        "status": status,
        "reason": reason,
        "fast_path": bool(fast_path),
        "receipt_written": bool(receipt_written),
        "scanned": int(scanned),
        "in_window": int(in_window),
        "too_recent": int(too_recent),
        "too_old": int(too_old),
        "eligible": int(eligible),
        "selected": int(selected),
        "deferred": int(deferred),
        "created": int(created),
        # In-window records accounted for by policy or prior receipts.
        # Never treat a deferred eligible delivery as a skipped one.
        "skipped": max(0, int(in_window) - int(eligible)) if summary is not None else 0,
    }
    for key in _CLASSIFY_KEYS:
        if summary is not None:
            out[key] = int(summary.get(key, 0))
        elif key == "unsupported":
            out[key] = int(decode_unsupported)
        else:
            out[key] = 0
    return out


def _undo_result(mode: str, status: str, reason: str, *, count: int = 0, preserved: int = 0) -> dict:
    count_key = "reversible" if mode == "preview_undo" else "reverted"
    return {
        "schema_version": SCHEMA_VERSION,
        "mode": mode,
        "status": status,
        "reason": reason,
        count_key: int(count),
        "preserved": int(preserved),
    }


def _is_sqlite_access_error(exc: sqlite3.Error) -> bool:
    code = getattr(exc, "sqlite_errorcode", None)
    if code in _SQLITE_ACCESS_CODES:
        return True
    msg = str(exc).lower()
    return "authorization denied" in msg or "permission denied" in msg


def _check_root(root: Path) -> None:
    info = root.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or root.resolve() != root.absolute()
        or info.st_uid != os.getuid()
    ):
        raise source.GuardError("hub_unsafe", "Unexpected data directory")


def _hub_fingerprint(root: Path) -> tuple[int, int, int]:
    info = source.local_file(root / "hub.sqlite3")
    return (info.st_dev, info.st_ino, int(getattr(info, "st_birthtime_ns", 0)))


def _ensure_catchup_dir(root: Path, *, create: bool) -> Path | None:
    _check_root(root)
    cur = root
    for idx, part in enumerate(CATCHUP_PARTS):
        cur = cur / part
        is_leaf = idx == len(CATCHUP_PARTS) - 1
        try:
            info = cur.lstat()
        except FileNotFoundError:
            if not create:
                return None
            try:
                os.mkdir(cur, 0o700)
            except FileExistsError:
                pass
            info = cur.lstat()
        if (
            not stat.S_ISDIR(info.st_mode)
            or cur.absolute() != cur.resolve()
            or info.st_uid != os.getuid()
        ):
            raise source.GuardError("receipt_dir_unsafe", "Unsafe catch-up directory")
        if is_leaf and (info.st_mode & 0o077):
            raise source.GuardError("receipt_dir_unsafe", "Unsafe catch-up directory mode")
    return cur


@contextmanager
def _catchup_lock(catchup_dir: Path):
    lock_path = catchup_dir / ".lock"
    flags = (
        os.O_CREAT
        | os.O_RDWR
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    fd = os.open(lock_path, flags, 0o600)
    try:
        fst = os.fstat(fd)
        lst = lock_path.lstat()
        if (
            not stat.S_ISREG(fst.st_mode)
            or fst.st_nlink != 1
            or fst.st_uid != os.getuid()
            or (fst.st_mode & 0o077)
            or not os.path.samestat(fst, lst)
        ):
            raise source.GuardError("state_file_unsafe", "Unsafe lock file")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise _LockBusy from None
        except OSError as exc:
            if exc.errno in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK):
                raise _LockBusy from None
            raise
        yield
    finally:
        os.close(fd)


def _read_state(catchup_dir: Path) -> dict | None:
    path = catchup_dir / "state.json"
    if not os.path.lexists(path):
        return None
    try:
        info = source.local_file(path)
    except FileNotFoundError:
        return None
    except source.GuardError:
        raise source.GuardError("state_file_unsafe", "Unsafe state file") from None
    if info.st_mode & 0o077:
        raise source.GuardError("state_file_unsafe", "Unsafe state file mode")
    try:
        data = source.strict_json(path)
    except (ValueError, TypeError, UnicodeDecodeError):
        return None
    if data.get("version") != SCHEMA_VERSION:
        return None
    return data


def _write_state(catchup_dir: Path, payload: dict) -> None:
    leaf = catchup_dir.lstat()
    if (
        not stat.S_ISDIR(leaf.st_mode)
        or catchup_dir.absolute() != catchup_dir.resolve()
        or leaf.st_uid != os.getuid()
        or (leaf.st_mode & 0o077)
    ):
        raise source.GuardError("receipt_dir_unsafe", "Unsafe catch-up directory")
    tmp = catchup_dir / f".state.{secrets.token_hex(8)}.tmp"
    flags = (
        os.O_WRONLY
        | os.O_CREAT
        | os.O_EXCL
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_CLOEXEC", 0)
    )
    fd = os.open(tmp, flags, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, sort_keys=True, separators=(",", ":"))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(tmp, catchup_dir / "state.json")
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def _clear_state(catchup_dir: Path) -> None:
    path = catchup_dir / "state.json"
    if not os.path.lexists(path):
        return
    try:
        info = path.lstat()
    except OSError:
        return
    if stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid():
        try:
            os.unlink(path)
        except OSError:
            pass


def _state_payload(
    hub_fp: tuple[int, int, int],
    settings: dict,
    notices_digest: str,
    in_window_digest: str,
) -> dict:
    return {
        "version": SCHEMA_VERSION,
        "hub_dev": hub_fp[0],
        "hub_ino": hub_fp[1],
        "hub_birthtime_ns": hub_fp[2],
        "policy_digest": source.digest(settings),
        "notices_digest": notices_digest,
        "in_window_digest": in_window_digest,
    }


def _map_policy_exception(exc: Exception) -> tuple[str, str]:
    if isinstance(exc, PermissionError):
        return "access_denied", "config_access_denied"
    if isinstance(exc, source.GuardError):
        return _POLICY_ERROR_MAP.get(exc.code, ("config_invalid", "config_invalid"))
    if isinstance(exc, (json.JSONDecodeError, UnicodeDecodeError, TypeError, ValueError, RecursionError)):
        return "config_invalid", "config_invalid"
    if isinstance(exc, FileNotFoundError):
        return "disabled", "canonical_config_missing"
    return "error", "unexpected_error"


def _map_source_exception(exc: Exception) -> tuple[str, str]:
    if isinstance(exc, PermissionError):
        return "access_denied", "notification_access_denied"
    if isinstance(exc, FileNotFoundError):
        return "source_missing", "notification_db_missing"
    if isinstance(exc, source.GuardError):
        return _SOURCE_ERROR_MAP.get(exc.code, ("source_unavailable", "notification_db_error"))
    if isinstance(exc, sqlite3.Error):
        if _is_sqlite_access_error(exc):
            return "access_denied", "notification_access_denied"
        return "source_unavailable", "notification_db_error"
    return "source_unavailable", "notification_db_error"


def _map_hub_exception(exc: Exception) -> tuple[str, str]:
    if isinstance(exc, PermissionError):
        return "access_denied", "hub_access_denied"
    if isinstance(exc, FileNotFoundError):
        return "hub_unavailable", "hub_missing"
    if isinstance(exc, source.GuardError):
        return _HUB_ERROR_MAP.get(exc.code, ("hub_unavailable", "hub_error"))
    if isinstance(exc, sqlite3.Error):
        if _is_sqlite_access_error(exc):
            return "access_denied", "hub_access_denied"
        return "hub_unavailable", "hub_error"
    return "hub_unavailable", "hub_error"


def _map_partial_apply_error(exc: restore.PartialApplyError) -> tuple[str, str]:
    code = exc.code
    partial = exc.created > 0 or exc.receipt_written
    if code == "receipt_dir_unsafe":
        return "error", "receipt_dir_unsafe"
    if code == "paused":
        return ("concurrent_change", "paused_mid_batch") if partial else ("paused", "paused")
    if code in _POLICY_ERROR_MAP:
        if partial:
            return "concurrent_change", "settings_changed_mid_batch"
        return _POLICY_ERROR_MAP[code]
    if code == "concurrent_change":
        return "concurrent_change", "concurrent_change"
    if code == "hub_changed":
        return ("concurrent_change", "hub_changed") if partial else ("hub_unavailable", "hub_changed")
    if code in _SOURCE_ERROR_MAP:
        return _SOURCE_ERROR_MAP[code]
    if code in _HUB_ERROR_MAP:
        return _HUB_ERROR_MAP[code]
    cause = exc.cause
    if isinstance(cause, PermissionError):
        return "access_denied", "notification_access_denied"
    if isinstance(cause, FileNotFoundError):
        return "source_missing", "notification_db_missing"
    if isinstance(cause, sqlite3.Error):
        if _is_sqlite_access_error(cause):
            return "access_denied", "hub_access_denied"
        return "hub_unavailable", "hub_error"
    return "error", "unexpected_error"


def _read_policy_checked(root: Path) -> tuple[dict | None, tuple[str, str] | None]:
    try:
        return source.policy(root, require_catchup=True), None
    except (
        source.GuardError,
        PermissionError,
        FileNotFoundError,
        OSError,
        ValueError,
        TypeError,
        RecursionError,
        KeyError,
        AttributeError,
    ) as exc:
        return None, _map_policy_exception(exc)


def run_catchup(data_dir: Path | str, *, now: int | None = None) -> dict:
    root = Path(data_dir)
    try:
        _check_root(root)
    except (source.GuardError, OSError) as exc:
        status, reason = _map_hub_exception(exc)
        return _catchup_result(status, reason)

    settings, policy_err = _read_policy_checked(root)
    if policy_err is not None or settings is None:
        status, reason = policy_err or ("disabled", "catchup_disabled")
        return _catchup_result(status, reason)

    try:
        restore._check_database(root)
    except (source.GuardError, OSError) as exc:
        status, reason = _map_hub_exception(exc)
        return _catchup_result(status, reason)

    try:
        catchup_dir = _ensure_catchup_dir(root, create=True)
        assert catchup_dir is not None
    except PermissionError:
        return _catchup_result("access_denied", "state_access_denied")
    except source.GuardError as exc:
        return _catchup_result("error", exc.code)
    except OSError:
        return _catchup_result("error", "unexpected_error")

    try:
        with _catchup_lock(catchup_dir):
            return _run_locked(root, catchup_dir, now=now)
    except _LockBusy:
        return _catchup_result("busy", "lock_busy")
    except PermissionError:
        return _catchup_result("access_denied", "state_access_denied")
    except source.GuardError as exc:
        if exc.code in ("receipt_dir_unsafe", "state_file_unsafe"):
            return _catchup_result("error", exc.code)
        return _catchup_result("error", "unexpected_error")
    except (OSError, sqlite3.Error, subprocess.SubprocessError, ValueError, TypeError, RecursionError):
        return _catchup_result("error", "unexpected_error")


def _run_locked(
    root: Path,
    catchup_dir: Path,
    *,
    now: int | None,
) -> dict:
    settings, policy_err = _read_policy_checked(root)
    if policy_err is not None or settings is None:
        status, reason = policy_err or ("disabled", "catchup_disabled")
        return _catchup_result(status, reason)

    try:
        identity = restore._check_database(root)
        hub_fp = _hub_fingerprint(root)
    except (source.GuardError, OSError) as exc:
        status, reason = _map_hub_exception(exc)
        return _catchup_result(status, reason)

    try:
        notices, counts = source.read_notifications()
    except (source.GuardError, OSError, sqlite3.Error, ValueError, TypeError, RecursionError) as exc:
        status, reason = _map_source_exception(exc)
        return _catchup_result(status, reason)

    cycle_now = now_ms() if now is None else int(now)
    oldest_allowed = cycle_now - MAX_AGE_MS
    newest_allowed = cycle_now - MIN_AGE_MS
    too_old = [n for n in notices if n.time < oldest_allowed]
    too_recent = [n for n in notices if n.time > newest_allowed]
    in_window = [n for n in notices if oldest_allowed <= n.time <= newest_allowed]

    scanned = counts.get("scanned", 0)
    decode_unsupported = counts.get("unsupported", 0)

    if not notices:
        return _catchup_result(
            "unchanged",
            "no_notifications",
            fast_path=True,
            scanned=scanned,
            decode_unsupported=decode_unsupported,
        )

    if not in_window:
        return _catchup_result(
            "unchanged",
            "no_eligible_window",
            fast_path=True,
            scanned=scanned,
            in_window=0,
            too_recent=len(too_recent),
            too_old=len(too_old),
            decode_unsupported=decode_unsupported,
        )

    notices_digest = source.digest(sorted((n.native, n.time, n.title, n.body, n.skip) for n in notices))
    in_window_digest = source.digest(
        sorted((n.native, n.time, n.title, n.body, n.skip) for n in in_window)
    )
    expected_state = _state_payload(hub_fp, settings, notices_digest, in_window_digest)

    cached = _read_state(catchup_dir)
    if cached == expected_state:
        try:
            if restore._check_database(root) == identity and source.policy(root, require_catchup=True) == settings:
                return _catchup_result(
                    "unchanged",
                    "unchanged_eligible",
                    fast_path=True,
                    scanned=scanned,
                    in_window=len(in_window),
                    too_recent=len(too_recent),
                    too_old=len(too_old),
                    decode_unsupported=decode_unsupported,
                )
        except (source.GuardError, OSError, ValueError, TypeError):
            pass

    issued = now_ms()
    device = restore._device()
    try:
        with _read_index(root) as db:
            db.execute("PRAGMA temp_store=MEMORY")
            db.execute("BEGIN")
            summary, events, prospect_settings, snapshot = restore._prospect(
                root,
                db,
                device,
                issued,
                require_catchup=True,
                notices=notices,
                counts=counts,
                eligible_notices=in_window,
                max_events=MAX_ADDITIONS_PER_RUN,
            )
        if restore._check_database(root) != identity:
            raise source.GuardError("hub_changed", "Database changed")
    except source.GuardError as exc:
        if exc.code == "concurrent_change":
            return _catchup_result(
                "concurrent_change",
                "concurrent_change",
                scanned=scanned,
                in_window=len(in_window),
                too_recent=len(too_recent),
                too_old=len(too_old),
                decode_unsupported=decode_unsupported,
            )
        if exc.code in _POLICY_ERROR_MAP:
            status, reason = _POLICY_ERROR_MAP[exc.code]
            return _catchup_result(
                status,
                reason,
                scanned=scanned,
                in_window=len(in_window),
                too_recent=len(too_recent),
                too_old=len(too_old),
                decode_unsupported=decode_unsupported,
            )
        status, reason = _map_hub_exception(exc)
        return _catchup_result(
            status,
            reason,
            scanned=scanned,
            in_window=len(in_window),
            too_recent=len(too_recent),
            too_old=len(too_old),
            decode_unsupported=decode_unsupported,
        )
    except (OSError, sqlite3.Error) as exc:
        status, reason = _map_hub_exception(exc)
        return _catchup_result(
            status,
            reason,
            scanned=scanned,
            in_window=len(in_window),
            too_recent=len(too_recent),
            too_old=len(too_old),
            decode_unsupported=decode_unsupported,
        )

    eligible_total = int(summary.get("eligible", 0))
    selected_count = len(events)
    deferred_count = max(0, eligible_total - selected_count)
    ambiguous_count = int(summary.get("ambiguous", 0))

    if selected_count == 0:
        if ambiguous_count == 0:
            _write_state(
                catchup_dir,
                _state_payload(hub_fp, prospect_settings, notices_digest, in_window_digest),
            )
        else:
            _clear_state(catchup_dir)
        return _catchup_result(
            "ok",
            "no_eligible",
            fast_path=False,
            receipt_written=False,
            scanned=scanned,
            in_window=len(in_window),
            too_recent=len(too_recent),
            too_old=len(too_old),
            eligible=eligible_total,
            selected=0,
            deferred=0,
            created=0,
            summary=summary,
        )

    _clear_state(catchup_dir)
    receipt_path = catchup_dir / f"receipt-{issued}-{secrets.token_hex(8)}.json"
    try:
        applied = restore._apply_events(
            root,
            identity,
            prospect_settings,
            events,
            snapshot,
            receipt_path,
            require_catchup=True,
            window_notices=in_window,
            require_private_dir=True,
            cleanup_unused_receipt=True,
        )
    except restore.PartialApplyError as exc:
        status, reason = _map_partial_apply_error(exc)
        return _catchup_result(
            status,
            reason,
            fast_path=False,
            receipt_written=exc.receipt_written,
            scanned=scanned,
            in_window=len(in_window),
            too_recent=len(too_recent),
            too_old=len(too_old),
            eligible=eligible_total,
            selected=selected_count,
            deferred=deferred_count,
            created=exc.created,
            summary=summary,
        )
    except source.GuardError as exc:
        if exc.code == "receipt_dir_unsafe":
            return _catchup_result(
                "error",
                "receipt_dir_unsafe",
                scanned=scanned,
                in_window=len(in_window),
                too_recent=len(too_recent),
                too_old=len(too_old),
                eligible=eligible_total,
                selected=selected_count,
                deferred=deferred_count,
                summary=summary,
            )
        raise

    created_count = int(applied["created"])
    if deferred_count == 0 and ambiguous_count == 0:
        try:
            post_fp = _hub_fingerprint(root)
            _write_state(
                catchup_dir,
                _state_payload(post_fp, prospect_settings, notices_digest, in_window_digest),
            )
        except (source.GuardError, OSError):
            pass

    return _catchup_result(
        "ok",
        "ok",
        fast_path=False,
        receipt_written=True,
        scanned=scanned,
        in_window=len(in_window),
        too_recent=len(too_recent),
        too_old=len(too_old),
        eligible=eligible_total,
        selected=selected_count,
        deferred=deferred_count,
        created=created_count,
        summary=summary,
    )


def _run_undo(data_dir: Path | str, receipt: Path | str, *, preview_only: bool) -> dict:
    mode = "preview_undo" if preview_only else "undo"
    root = Path(data_dir)
    receipt_path = Path(receipt)
    try:
        _check_root(root)
    except (source.GuardError, OSError) as exc:
        status, reason = _map_hub_exception(exc)
        return _undo_result(mode, status, reason)

    try:
        info = source.local_file(receipt_path)
        if info.st_mode & 0o077:
            raise source.GuardError("invalid_receipt", "Invalid receipt")
        source.strict_json(receipt_path)
    except PermissionError:
        return _undo_result(mode, "access_denied", "receipt_access_denied")
    except (FileNotFoundError, source.GuardError, json.JSONDecodeError, UnicodeDecodeError, TypeError, ValueError):
        return _undo_result(mode, "invalid_receipt", "invalid_receipt")
    except OSError:
        return _undo_result(mode, "invalid_receipt", "invalid_receipt")

    catchup_dir = None
    if not preview_only:
        try:
            catchup_dir = _ensure_catchup_dir(root, create=False)
        except PermissionError:
            return _undo_result(mode, "access_denied", "state_access_denied")
        except source.GuardError as exc:
            return _undo_result(mode, "error", exc.code)
        except OSError:
            return _undo_result(mode, "error", "unexpected_error")

    def execute() -> dict:
        try:
            res = restore.undo(root, receipt_path, preview_only=preview_only)
        except PermissionError:
            return _undo_result(mode, "access_denied", "hub_access_denied")
        except FileNotFoundError:
            return _undo_result(mode, "hub_unavailable", "hub_missing")
        except source.GuardError as exc:
            if exc.code == "invalid_receipt":
                return _undo_result(mode, "invalid_receipt", "invalid_receipt")
            status, reason = _map_hub_exception(exc)
            return _undo_result(mode, status, reason)
        except (OSError, sqlite3.Error) as exc:
            status, reason = _map_hub_exception(exc)
            return _undo_result(mode, status, reason)
        except (ValueError, TypeError, RecursionError, KeyError, AttributeError):
            return _undo_result(mode, "error", "unexpected_error")
        if not preview_only and catchup_dir is not None:
            _clear_state(catchup_dir)
        key = "reversible" if preview_only else "reverted"
        return _undo_result(mode, "ok", "ok", count=res[key], preserved=res["preserved"])

    if catchup_dir is None:
        return execute()
    try:
        with _catchup_lock(catchup_dir):
            return execute()
    except _LockBusy:
        return _undo_result(mode, "busy", "lock_busy")
    except PermissionError:
        return _undo_result(mode, "access_denied", "state_access_denied")
    except source.GuardError as exc:
        return _undo_result(mode, "error", exc.code)
    except OSError:
        return _undo_result(mode, "error", "unexpected_error")


def preview_undo(data_dir: Path | str, receipt: Path | str) -> dict:
    return _run_undo(data_dir, receipt, preview_only=True)


def apply_undo(data_dir: Path | str, receipt: Path | str) -> dict:
    return _run_undo(data_dir, receipt, preview_only=False)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data-dir", type=Path, required=True, metavar="ROOT")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--preview-undo", type=Path, metavar="RECEIPT")
    mode.add_argument("--undo", type=Path, metavar="RECEIPT")
    opts = parser.parse_args(argv)
    if opts.preview_undo is not None:
        result = preview_undo(opts.data_dir, opts.preview_undo)
    elif opts.undo is not None:
        result = apply_undo(opts.data_dir, opts.undo)
    else:
        result = run_catchup(opts.data_dir)
    print(json.dumps(result, sort_keys=True, separators=(",", ":")))
    return exit_code(result)


if __name__ == "__main__":
    raise SystemExit(main())
