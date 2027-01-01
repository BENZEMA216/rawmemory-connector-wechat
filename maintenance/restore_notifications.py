"""Manually reconcile retained WeChat notifications with a personal Raw Memory Hub.

The owner CLI and the optional bounded catch-up share verification and undo.
Run with the installed Hub Python. The default operation is read-only.
"""

from __future__ import annotations

import argparse
import hmac
import json
import os
import re
import secrets
import sqlite3
import stat
import subprocess
import sys
from contextlib import closing
from pathlib import Path

from context_collectors.capture_audit import _read_index
from context_collectors.runtime import hostname_device_id
from context_hub.models import now_ms
from context_hub.store import HubStore

sys.path.insert(0, str(Path(__file__).resolve().parent))
import notification_plan as plan
import notification_source as source


def _device():
    explicit = os.environ.get("CONTEXT_HUB_DEVICE_ID", "")
    if explicit.strip():
        return explicit
    # Use the same label as the native helper, including when DNS changes.
    if sys.platform == "darwin":
        proc = subprocess.run(
            ["/usr/sbin/scutil", "--get", "ComputerName"],
            capture_output=True,
            text=True,
            timeout=3,
            check=False,
        )
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    return hostname_device_id()


class SupplementStore(HubStore):
    """Defer local supplement appends until the caller validates the entire transaction.

    An interrupted ingest is not a user withdrawal. Don't write an early L0
    event and then tombstone it: that would also block any legitimate retry.
    The Hub flushes its batch queue on success and discards it on rollback.
    """

    def __init__(self, root: Path, *, kind: str, connector: str, mode: str):
        self._expected = (kind, connector, mode)
        super().__init__(root)

    def _append_raw_event(self, event):
        connector = event["provenance"]["connector"]
        if (event["kind"], connector) != self._expected[:2]:
            # An unrelated event nested in the transaction keeps its own protocol.
            return super()._append_raw_event(event)
        scope = (event["kind"], connector, event["context"].get("capture_mode"))
        if event["source"] != "wechat" or scope != self._expected or self._batch.conn is None:
            raise ValueError("Unexpected local supplement")
        privacy = event["privacy"]
        if (privacy.get("tier") != "local_only" or privacy.get("locked") is not True
                or privacy.get("device_bound") is not True):
            raise ValueError("Changed supplement visibility")
        self._batch.deferred_archives.append(dict(event))


class PartialApplyError(source.GuardError):
    def __init__(
        self,
        code: str,
        message: str,
        *,
        created: int = 0,
        receipt_written: bool = False,
        cause: Exception | None = None,
    ):
        super().__init__(code, message)
        self.created = created
        self.receipt_written = receipt_written
        self.cause = cause


def _check_database(root):
    info = root.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or root.resolve() != root.absolute()
        or info.st_uid != os.getuid()
    ):
        raise source.GuardError("hub_unsafe", "Unexpected data directory")
    return source.guard_sqlite(root / "hub.sqlite3")[:2]


def _window(root, db, notices, inserted, *, window_notices=None):
    target = notices if window_notices is None else window_notices
    pad = plan.HOUR if window_notices is None else 2 * plan.HOUR
    start = min((x.time for x in target), default=0) - pad
    end = max((x.time for x in target), default=0) + pad
    rows = db.execute(
        """
        SELECT id, source_id, revision, updated_at, deleted
          FROM raw_events WHERE source='wechat' AND t_start BETWEEN ? AND ?
          ORDER BY t_start,id
    """,
        (start, end),
    )
    tombstones = root / "raw/_tombstones.jsonl"
    info = source.local_file(tombstones) if os.path.lexists(tombstones) else None
    return source.digest(
        [
            sorted((n.native, n.time, n.title, n.body, n.skip) for n in notices),
            # A newly imported old archive can change the set of known sessions.
            db.execute("SELECT count(*) FROM raw_events WHERE source='wechat'").fetchone()[0] - len(inserted),
            [tuple(row) for row in rows if row["source_id"] not in inserted],
            (info.st_ino, info.st_size, info.st_mtime_ns) if info else None,
        ]
    )


def _prospect(
    root,
    db,
    device,
    issued,
    *,
    require_catchup=False,
    notices=None,
    counts=None,
    eligible_notices=None,
    max_events=None,
):
    settings = source.policy(root, require_catchup=require_catchup)
    if notices is None or counts is None:
        notices, counts = source.read_notifications()
    summary, events = plan.compare(root, db, settings, notices, counts, eligible_notices=eligible_notices)
    if max_events is not None:
        events = events[:max_events]
    for item in events:
        item["device_id"] = device
    snapshot = _window(root, db, notices, set(), window_notices=eligible_notices)
    stamp = source.digest([issued, _check_database(root), settings, events, snapshot])
    if source.policy(root, require_catchup=require_catchup) != settings:
        raise source.GuardError("concurrent_change", "Settings changed")
    return {**summary, "plan": f"{issued}.{stamp}"}, events, settings, snapshot


def preview(root: Path):
    original = _check_database(root)
    with _read_index(root) as db:
        db.execute("PRAGMA temp_store=MEMORY")
        db.execute("BEGIN")
        result, _, _, _ = _prospect(root, db, _device(), now_ms())
    if original != _check_database(root):
        raise source.GuardError("hub_changed", "Database changed")
    return result


def _tag(token, item):
    data = [
        item["provenance"]["source_id"],
        item["t_start"],
        item["context"]["session_id"],
        item["device_id"],
    ]
    return hmac.digest(bytes.fromhex(token), source.digest(data).encode(), "sha256").hex()


def _save_receipt(path, token, *, require_private_dir=False):
    # Create before writing the first independent receipt. Partial runs remain reversible.
    parent_info = path.parent.lstat()
    if (
        not stat.S_ISDIR(parent_info.st_mode)
        or path.parent.resolve() != path.parent.absolute()
        or parent_info.st_uid != os.getuid()
        or (require_private_dir and (parent_info.st_mode & 0o077))
    ):
        raise source.GuardError("receipt_dir_unsafe", "Unsafe receipt directory")
    flags = os.O_WRONLY | os.O_NOFOLLOW | os.O_EXCL | os.O_CREAT | getattr(os, "O_CLOEXEC", 0)
    with os.fdopen(os.open(path, flags, 0o600), "w") as handle:
        json.dump({"version": 1, "undo": token}, handle)
        handle.flush()
        os.fsync(handle.fileno())


def _same_inputs(root, identity, settings, *, require_catchup=False):
    if _check_database(root) != identity:
        raise source.GuardError("hub_changed", "Database changed")
    if source.policy(root, require_catchup=require_catchup) != settings:
        raise source.GuardError("concurrent_change", "Permissions changed")


def _apply_events(
    root: Path,
    identity,
    settings: dict,
    events: list[dict],
    snapshot: str,
    receipt: Path,
    *,
    require_catchup: bool = False,
    window_notices=None,
    require_private_dir: bool = False,
    cleanup_unused_receipt: bool = False,
):
    token = secrets.token_hex(32)
    _save_receipt(receipt, token, require_private_dir=require_private_dir)
    inserted = set()
    attempted = False
    try:
        with closing(SupplementStore(root, kind="notification_message", connector=plan.CONNECTOR, mode=plan.MODE)) as store:
            # One transaction per notice. A late pause or interruption cannot
            # invalidate earlier L0 appends or leave the owner without an undo.
            for item in events:
                _same_inputs(root, identity, settings, require_catchup=require_catchup)
                notices, _ = source.read_notifications()
                with store.batch_write():
                    _same_inputs(root, identity, settings, require_catchup=require_catchup)
                    db = store._batch.conn
                    if snapshot != _window(root, db, notices, inserted, window_notices=window_notices):
                        raise source.GuardError("concurrent_change", "Recent history or notifications changed")
                    identifier = item["provenance"]["source_id"]
                    row = db.execute(
                        "SELECT id FROM raw_events WHERE source='wechat' AND source_id=?", (identifier,)
                    ).fetchone()
                    if row:
                        raise source.GuardError("concurrent_change", "Concurrent receipt")
                    item["provenance"]["extra"] = {"owner_notification_repair": _tag(token, item)}
                    result = store.ingest_event(item)
                    if result["status"] != "created" or len(store._batch.deferred_archives) != 1:
                        raise source.GuardError("concurrent_change", "Unexpected receipt")
                    attempted = True
                inserted.add(identifier)
    except Exception as exc:
        receipt_written = True
        if cleanup_unused_receipt and not attempted:
            try:
                os.unlink(receipt)
                receipt_written = False
            except OSError:
                receipt_written = True
        if isinstance(exc, PartialApplyError):
            raise
        if require_catchup:
            code = exc.code if isinstance(exc, source.GuardError) else "apply_interrupted"
            raise PartialApplyError(
                code,
                str(exc),
                created=len(inserted),
                receipt_written=receipt_written,
                cause=exc,
            ) from exc
        raise
    return {"created": len(inserted)}


def apply(root: Path, requested: str, receipt: Path):
    if not re.fullmatch(r"[0-9]{13}\.[0-9a-f]{64}", requested):
        raise ValueError("Fresh preview required")
    issued = int(requested.partition(".")[0])
    if not 0 <= now_ms() - issued < 600_000:
        raise ValueError("Expired preview")
    identity = _check_database(root)
    device = _device()
    with _read_index(root) as db:
        db.execute("PRAGMA temp_store=MEMORY")
        db.execute("BEGIN")
        result, events, settings, snapshot = _prospect(root, db, device, issued)
    if not events or not hmac.compare_digest(requested, result["plan"]):
        raise ValueError("Refresh preview")
    return _apply_events(root, identity, settings, events, snapshot, receipt)


def _cited(store, db, raw_id):
    return bool(
        db.execute(
            """
        SELECT 1 FROM decision_evidence WHERE raw_id=:raw
        UNION ALL SELECT 1 FROM memory_evidence WHERE raw_id=:raw
        UNION ALL SELECT 1 FROM relation_edges WHERE src_id=:raw OR dst_id=:raw OR evidence_raw_id=:raw
        UNION ALL SELECT 1 FROM links WHERE (src_id=:raw OR dst_id=:raw) AND method IN ('manual','explicit')
        LIMIT 1
    """,
            {"raw": raw_id},
        ).fetchone()
        or store.review_sources(db, {raw_id})
    )


def _unchanged(row, item, log):
    """A project inferred by the Hub is the sole permissible projection change."""
    if row["revision"] == 1:
        return True
    if (
        row["revision"] != 2
        or not row["project"]
        or item.get("project") != row["project"]
        or item["context"].get("project") != row["project"]
        or item["context"].get("project_inferred") is not True
    ):
        return False
    stamp = plan.day(item["t_start"])
    path = log.root / stamp[:4] / stamp[4:6] / stamp[6:] / "wechat.jsonl"
    try:
        source.local_file(path)
        originals = [e for e in log._records(path) if e.get("id") == row["id"]]
    except (ValueError, OSError, TypeError):
        return False
    stripped = {**item, "context": dict(item["context"])}
    del stripped["project"], stripped["context"]["project"], stripped["context"]["project_inferred"]
    return len(originals) == 1 and source.digest(originals[0]) == source.digest(stripped)


def undo(root: Path, receipt: Path, *, preview_only=False):
    info = source.local_file(receipt)
    data = source.strict_json(receipt)
    token = data.get("undo")
    if (
        info.st_mode & 0o077
        or data.get("version") != 1
        or not isinstance(token, str)
        or not re.fullmatch("[0-9a-f]{64}", token)
    ):
        raise source.GuardError("invalid_receipt", "Invalid receipt")
    identity = _check_database(root)
    with closing(HubStore(root, read_only=preview_only)) as store, store._tx(not preview_only) as db:
        overrides = store.raw_log.privacy_overrides()
        ids = []
        preserved = 0
        for row in db.execute(
            """
            SELECT id,revision,project,privacy_tier,source_id,event_json FROM raw_events
             WHERE source='wechat' AND connector=? AND source_id LIKE 'wechat:notification-history:%'
               AND kind='notification_message' AND deleted=0
        """,
            (plan.CONNECTOR,),
        ):
            item = json.loads(row["event_json"])
            proof = item["provenance"].get("extra", {}).get("owner_notification_repair")
            if not isinstance(proof, str) or not hmac.compare_digest(proof, _tag(token, item)):
                continue
            if (
                item.get("id") != row["id"]
                or item["provenance"]["source_id"] != row["source_id"]
                or item["context"].get("capture_mode") != plan.MODE
                or not _unchanged(row, item, store.raw_log)
                or row["privacy_tier"] != "local_only"
                or item["privacy"].get("locked") is not True
                or item["privacy"].get("device_bound") is not True
                or row["id"] in overrides
                or _cited(store, db, row["id"])
            ):
                preserved += 1
            else:
                ids.append(row["id"])
        if identity != _check_database(root):
            raise source.GuardError("hub_changed", "Database changed")
        if preview_only:
            return {"reversible": len(ids), "preserved": preserved}
        if ids:
            result = store._soft_delete_raw_ids_in_tx(
                db, ids, now=now_ms(), record_tombstones=True, record_replay_guards=True
            )
            if result["deleted"] != len(ids):
                raise source.GuardError("hub_error", "Incomplete withdrawal")
        return {"reverted": len(ids), "preserved": preserved}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path.home() / ".local/share/context-hub-v2")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--apply", metavar="PREVIEW")
    mode.add_argument("--undo", type=Path, metavar="RECEIPT")
    mode.add_argument("--preview-undo", type=Path, metavar="RECEIPT")
    parser.add_argument("--receipt", type=Path)
    opts = parser.parse_args()
    if (opts.receipt is not None) != (opts.apply is not None):
        parser.error("Use --receipt exactly with --apply")
    try:
        if opts.preview_undo is not None:
            output = undo(opts.root, opts.preview_undo, preview_only=True)
        elif opts.undo is not None:
            output = undo(opts.root, opts.undo)
        elif opts.apply is not None:
            output = apply(opts.root, opts.apply, opts.receipt)
        else:
            output = preview(opts.root)
    except (
        ValueError,
        OSError,
        TypeError,
        RecursionError,
        AttributeError,
        KeyError,
        sqlite3.Error,
        subprocess.SubprocessError,
    ):
        print(
            json.dumps(
                {
                    "status": "unavailable",
                    "action": "Check settings, sources and any existing receipt before retrying.",
                }
            )
        )
        return 1
    print(json.dumps(output, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
