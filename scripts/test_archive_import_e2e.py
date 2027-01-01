"""Isolated Hub runtime E2E tests for owner-selected chat archive import.

Uses explicit temporary `HubStore` instances, an isolated temporary `$HOME`, synthetic
fixtures, and an ephemeral loopback Workbench router (`build_channels_and_vault_router`).
Automatically skips when Hub runtime packages are not installed in the active Python.
"""
from __future__ import annotations

import contextlib
import datetime
import io
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.request
import zipfile
from pathlib import Path
from typing import Any

try:
    import uvicorn
    from context_collectors.chat import (
        default_chat_inbox_dir,
        load_chat_allowlist,
        save_chat_allowlist,
    )
    from context_eval.plugin_manager import PluginManager
    from context_eval.security import LocalhostSecurityMiddleware
    from context_eval.workbench_channels_vault import build_channels_and_vault_router
    from context_hub.store import HubStore
    from fastapi import FastAPI

    _HUB_RUNTIME_AVAILABLE = True
except ImportError:
    _HUB_RUNTIME_AVAILABLE = False

REPO_ROOT = Path(__file__).resolve().parent.parent
SYNC_INBOX_SCRIPT = REPO_ROOT / "scripts" / "sync_inbox.py"
RUNTIME_BIN = str(Path(sys.executable).resolve().parent)

NOW_UTC = datetime.datetime.now(datetime.timezone.utc)  # noqa: UP017 (also runs on Python 3.9)
TS_120D = NOW_UTC - datetime.timedelta(days=120)
TS_200D = NOW_UTC - datetime.timedelta(days=200)
TS_400D = NOW_UTC - datetime.timedelta(days=400)


def _iso(dt: datetime.datetime, delta_sec: int = 0) -> str:
    return (dt + datetime.timedelta(seconds=delta_sec)).strftime("%Y-%m-%dT%H:%M:%SZ")


def _epoch_sec(dt: datetime.datetime, delta_sec: int = 0) -> int:
    return int((dt + datetime.timedelta(seconds=delta_sec)).timestamp())


def _set_old_mtime(path: Path, days_ago: int = 150) -> None:
    ts = (NOW_UTC - datetime.timedelta(days=days_ago)).timestamp()
    os.utime(path, (ts, ts))


def _make_old_generic_jsonl(
    *,
    session_id: str = "syn_room_jsonl_01",
    session_name: str = "SynRoomJsonl",
    owner_alias: str = "SynOwnerAlpha",
    peer_alias: str = "SynPeerBeta",
    id_prefix: str = "syn_j",
    extra_msg: bool = False,
) -> bytes:
    rows: list[dict[str, Any]] = [
        {
            "serverId": f"{id_prefix}_101",
            "localId": "1",
            "createTime": _epoch_sec(TS_120D, 0),
            "senderName": peer_alias,
            "isSelf": False,
            "content": "Synthetic peer update from 120 days ago.",
            "sessionId": session_id,
            "sessionName": session_name,
        },
        {
            "serverId": f"{id_prefix}_102",
            "localId": "2",
            "createTime": _epoch_sec(TS_120D, 60),
            "senderName": "SynOwnerFlagged",
            "isSelf": True,
            "content": "Synthetic self message via explicit flag.",
            "sessionId": session_id,
            "sessionName": session_name,
        },
        {
            "localId": "3",
            "createTime": _epoch_sec(TS_200D, 0),
            "senderDisplayName": owner_alias,
            "content": "Synthetic self message via configured self_names alias (200d ago).",
            "sessionId": session_id,
            "sessionName": session_name,
        },
        {
            "serverId": f"{id_prefix}_104",
            "localId": "4",
            "createTime": _epoch_sec(TS_400D, 0),
            "senderName": "我",
            "content": "Synthetic self message via default label from 400 days ago.",
            "sessionId": session_id,
            "sessionName": session_name,
        },
        {
            "serverId": f"{id_prefix}_105",
            "localId": "5",
            "createTime": _epoch_sec(TS_400D, 120),
            "senderName": "SynOwnerIsSend",
            "isSend": 1,
            "content": "Synthetic self message via isSend=1 from 400 days ago.",
            "sessionId": session_id,
            "sessionName": session_name,
        },
    ]
    if extra_msg:
        rows.append(
            {
                "serverId": f"{id_prefix}_106",
                "localId": "6",
                "createTime": _epoch_sec(TS_120D, 300),
                "senderName": peer_alias,
                "isSelf": False,
                "content": "Synthetic incremental follow-up message.",
                "sessionId": session_id,
                "sessionName": session_name,
            }
        )
    return ("\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n").encode("utf-8")


def _make_old_standard_jsonl(
    *,
    session_id: str = "syn_room_std_01@chatroom",
    session_name: str = "SynStdGroup",
    owner_alias: str = "SynOwnerAlpha",
    peer_alias: str = "SynPeerGamma",
) -> bytes:
    lines = [
        {
            "_type": "header",
            "meta": {
                "platform": "wechat",
                "type": "group",
                "groupId": session_id,
                "name": session_name,
            },
        },
        {"_type": "member", "platformId": "syn_u_owner", "accountName": owner_alias, "isSelf": True},
        {"_type": "member", "platformId": "syn_u_peer", "accountName": peer_alias, "isSelf": False},
        {
            "_type": "message",
            "type": 1,
            "serverId": "syn_std_201",
            "sender": "syn_u_owner",
            "timestamp": _epoch_sec(TS_200D, 10),
            "content": "Synthetic standard-archive self turn (200d ago).",
        },
        {
            "_type": "message",
            "type": 1,
            "serverId": "syn_std_202",
            "sender": "syn_u_peer",
            "timestamp": _epoch_sec(TS_200D, 70),
            "content": "Synthetic standard-archive peer turn (200d ago).",
        },
    ]
    return ("\n".join(json.dumps(r, ensure_ascii=False) for r in lines) + "\n").encode("utf-8")


def _make_old_zip_bundle(
    *,
    owner_alias: str = "SynOwnerAlpha",
    peer_alias: str = "SynPeerDelta",
    id_prefix: str = "syn_z",
) -> bytes:
    inner_jsonl = "\n".join(
        json.dumps(r, ensure_ascii=False)
        for r in [
            {
                "serverId": f"{id_prefix}_301",
                "createTime": _epoch_sec(TS_120D, 200),
                "senderDisplayName": owner_alias,
                "content": "Synthetic ZIP inner JSONL self message via alias (120d ago).",
                "sessionId": "syn_room_zip_jsonl",
                "sessionName": "SynZipJsonlRoom",
            },
            {
                "localId": "2",
                "createTime": _epoch_sec(TS_400D, 200),
                "senderDisplayName": peer_alias,
                "content": "Synthetic ZIP inner JSONL peer message without serverId (400d ago).",
                "sessionId": "syn_room_zip_jsonl",
                "sessionName": "SynZipJsonlRoom",
            },
        ]
    ).encode("utf-8")
    inner_session_json = json.dumps(
        {
            "platform": "wechat",
            "account": {"wxid": "syn_owner_wxid_01"},
            "session": {
                "wxid": "syn_room_zip_sess",
                "displayName": "SynZipSessionRoom",
                "isGroup": False,
            },
            "senders": [
                {"senderID": 1, "accountId": "syn_owner_wxid_01", "displayName": "SynOwnerAccount"},
                {"senderID": 2, "accountId": "syn_peer_wxid_02", "displayName": peer_alias},
            ],
            "messages": [
                {
                    "serverId": f"{id_prefix}_401",
                    "createTime": _epoch_sec(TS_200D, 300),
                    "senderID": 1,
                    "content": "Synthetic ZIP session-envelope self message (200d ago).",
                },
                {
                    "serverId": f"{id_prefix}_402",
                    "createTime": _epoch_sec(TS_200D, 360),
                    "senderID": 2,
                    "content": "Synthetic ZIP session-envelope peer message (200d ago).",
                },
            ],
        },
        ensure_ascii=False,
    ).encode()
    inner_csv = (
        "serverId,timestamp,sender,is_self,content,session_id,session_name\n"
        f"{id_prefix}_501,{_iso(TS_400D, 0)},{owner_alias},0,Synthetic ZIP CSV self (400d ago),syn_room_zip_csv,SynZipCsv\n"
    ).encode()

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("exports/nested_old_chat.jsonl", inner_jsonl)
        zf.writestr("exports/nested_session_old.json", inner_session_json)
        zf.writestr("exports/nested_old.csv", inner_csv)
        zf.writestr("__MACOSX/exports/._nested_old_chat.jsonl", b"ignored-metadata")
        zf.writestr("exports/chat_allowlist.json", b'{"watch_dirs": []}')
    return buf.getvalue()


class _IsolatedHubWorkbench:
    """Temporary HubStore + ephemeral 127.0.0.1 Workbench router with zero real-data access."""

    def __init__(self, *, install_plugin: bool = False) -> None:
        self.install_plugin = install_plugin
        self._tmp = tempfile.TemporaryDirectory(prefix="rm-wx-hub-e2e-")
        self.base = Path(self._tmp.name)
        self.fake_home = self.base / "home"
        self.fake_home.mkdir(mode=0o700)
        self.data_dir = self.base / "hub_data"
        self.data_dir.mkdir(mode=0o700)
        self.captured_sync_bodies: list[dict[str, Any]] = []
        self._orig_home = os.environ.get("HOME")
        self._orig_warmup = os.environ.get("RAW_MEMORY_DISABLE_WARMUP")
        self.store: Any = None
        self.plugin_mgr: Any = None
        self.router: Any = None
        self.server: Any = None
        self.thread: threading.Thread | None = None
        self.sock: socket.socket | None = None
        self.base_url = ""

    def __enter__(self):
        os.environ["HOME"] = str(self.fake_home)
        os.environ["RAW_MEMORY_DISABLE_WARMUP"] = "1"
        self.store = HubStore(self.data_dir, initialize_memory=True)
        self.plugin_mgr = PluginManager(self.data_dir)
        if self.install_plugin:
            pdir = self.data_dir / "plugins" / "rawmemory-connector-wechat"
            (pdir / "scripts").mkdir(parents=True, mode=0o700)
            shutil.copy2(REPO_ROOT / "manifest.json", pdir / "manifest.json")
            shutil.copy2(SYNC_INBOX_SCRIPT, pdir / "scripts" / "sync_inbox.py")
            os.chmod(pdir / "scripts" / "sync_inbox.py", 0o700)
            self.plugin_mgr.set_enabled("rawmemory-connector-wechat", True)

        app = FastAPI()
        captured = self.captured_sync_bodies

        @app.middleware("http")
        async def _capture_sync(request, call_next):
            if request.url.path == "/api/channels/sync" and request.method == "POST":
                raw = await request.body()
                with contextlib.suppress(ValueError):
                    captured.append(json.loads(raw.decode("utf-8")))
            return await call_next(request)

        app.add_middleware(LocalhostSecurityMiddleware)
        self.router = build_channels_and_vault_router(
            self.data_dir,
            self.store,
            plugin_mgr=self.plugin_mgr,
            allow_collector_probes=False,
        )
        app.include_router(self.router)

        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(16)
        port = self.sock.getsockname()[1]
        self.base_url = f"http://127.0.0.1:{port}"

        config = uvicorn.Config(app, host="127.0.0.1", port=port, log_level="error", lifespan="off")
        self.server = uvicorn.Server(config)
        self.server.install_signal_handlers = lambda: None
        self.thread = threading.Thread(target=self.server.run, kwargs={"sockets": [self.sock]}, daemon=True)
        self.thread.start()

        deadline = time.monotonic() + 10.0
        while not self.server.started and time.monotonic() < deadline:
            time.sleep(0.02)
        if not self.server.started:
            raise RuntimeError("Ephemeral loopback Workbench failed to start")
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        if self.server is not None:
            self.server.should_exit = True
        if self.thread is not None:
            self.thread.join(timeout=5.0)
        if self.sock is not None:
            with contextlib.suppress(OSError):
                self.sock.close()
        if self.router is not None and hasattr(self.router, "shutdown_background_tasks"):
            with contextlib.suppress(Exception):
                self.router.shutdown_background_tasks()
        if self.store is not None:
            with contextlib.suppress(Exception):
                self.store.close()
        if self._orig_home is None:
            os.environ.pop("HOME", None)
        else:
            os.environ["HOME"] = self._orig_home
        if self._orig_warmup is None:
            os.environ.pop("RAW_MEMORY_DISABLE_WARMUP", None)
        else:
            os.environ["RAW_MEMORY_DISABLE_WARMUP"] = self._orig_warmup
        self._tmp.cleanup()

    def post_json(self, path: str, body: dict[str, Any] | None = None) -> tuple[int, dict[str, Any]]:
        data = json.dumps({} if body is None else body).encode("utf-8")
        req = urllib.request.Request(
            self.base_url + path,
            data=data,
            headers={"Content-Type": "application/json"},
            method="POST",
        )
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(req, timeout=15) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))

    def run_sync_inbox_cli(self) -> tuple[int, dict[str, Any], str, str]:
        cmd = [
            sys.executable,
            "-IB",
            str(SYNC_INBOX_SCRIPT),
            "--endpoint",
            self.base_url,
            "--data-dir",
            str(self.data_dir),
        ]
        env = {
            "PATH": f"{RUNTIME_BIN}:/usr/bin:/bin",
            "HOME": str(self.fake_home),
            "LANG": "C.UTF-8",
            "PYTHONNOUSERSITE": "1",
        }
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=20, check=False)
        parsed = json.loads(proc.stdout.strip()) if proc.stdout.strip() else {}
        return proc.returncode, parsed, proc.stdout, proc.stderr

    def run_plugin_action(self) -> tuple[int, dict[str, Any]]:
        orig_path = os.environ.get("PATH", "")
        os.environ["PATH"] = f"{RUNTIME_BIN}:{orig_path}"
        try:
            return self.post_json("/api/plugins/rawmemory-connector-wechat/action/sync_inbox")
        finally:
            os.environ["PATH"] = orig_path


@unittest.skipUnless(_HUB_RUNTIME_AVAILABLE, "Requires Raw Memory Hub runtime libraries")
class IsolatedHubArchiveImportTests(unittest.TestCase):
    def test_old_jsonl_zip_self_attribution_and_repeat_runs(self) -> None:
        with _IsolatedHubWorkbench() as wb:
            selected_dir = wb.base / "selected_old_exports"
            selected_dir.mkdir()
            f_generic = selected_dir / "old_generic_120_400d.jsonl"
            f_std = selected_dir / "old_std_200d.jsonl"
            f_zip = selected_dir / "old_bundle_120_400d.zip"
            f_generic.write_bytes(_make_old_generic_jsonl())
            f_std.write_bytes(_make_old_standard_jsonl())
            f_zip.write_bytes(_make_old_zip_bundle())
            for item in (f_generic, f_std, f_zip):
                _set_old_mtime(item, days_ago=180)

            save_chat_allowlist(
                default_chat_inbox_dir(wb.data_dir) / "chat_allowlist.json",
                {"self_names": ["SynOwnerAlpha"], "watch_dirs": [str(selected_dir)]},
            )

            # Pass 1: initial sync via sync_inbox.py (no since_days; migrates legacy -> canonical).
            rc1, out1, _raw1, err1 = wb.run_sync_inbox_cli()
            self.assertEqual(rc1, 0, err1)
            self.assertEqual(wb.captured_sync_bodies, [{"collector": "chat"}])
            # 5 (generic) + 2 (standard) + 5 (ZIP: 2 JSONL + 2 session JSON + 1 CSV) = 12
            self.assertEqual(out1, {"status": "ok", "ingest": {"created": 12, "updated": 0, "existing": 0}})

            rows = wb.store.list_raw(sources=["wechat"], limit=100, agent=False)
            self.assertEqual(len(rows), 12)
            cutoff_90d_ms = int((NOW_UTC - datetime.timedelta(days=90)).timestamp() * 1000)
            self.assertTrue(all(int(r["t_start"]) < cutoff_90d_ms for r in rows))
            self.assertTrue(all(r.get("valid_until") is None for r in rows))
            actors = [r["actor"] for r in rows]
            self.assertEqual(actors.count("self"), 8)
            self.assertNotIn("SynOwnerAlpha", actors)

            # Pass 2: unchanged files -> O(1) checkpoint skip.
            rc2, out2, _raw2, err2 = wb.run_sync_inbox_cli()
            self.assertEqual(rc2, 0, err2)
            self.assertEqual(out2, {"status": "ok", "ingest": {"created": 0, "updated": 0, "existing": 0}})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 12)

            # Pass 3: duplicate re-export filenames (checkpoint bypass) -> deduplicated (0 created, 10 existing).
            (selected_dir / "old_generic_copy.jsonl").write_bytes(_make_old_generic_jsonl())
            (selected_dir / "old_bundle_copy.zip").write_bytes(_make_old_zip_bundle())
            rc3, out3, _raw3, err3 = wb.run_sync_inbox_cli()
            self.assertEqual(rc3, 0, err3)
            self.assertEqual(out3, {"status": "ok", "ingest": {"created": 0, "updated": 0, "existing": 10}})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 12)

            # Pass 4: append 1 new message -> incremental create.
            f_generic.write_bytes(_make_old_generic_jsonl(extra_msg=True))
            rc4, out4, _raw4, err4 = wb.run_sync_inbox_cli()
            self.assertEqual(rc4, 0, err4)
            self.assertEqual(out4, {"status": "ok", "ingest": {"created": 1, "updated": 0, "existing": 5}})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 13)

            # Pass 5: withdraw 1 message and bump mtime -> tombstoned, not resurrected.
            deleted = wb.store.delete_raw_by_source("wechat", "chat-for-agent/wechat", "wechat:syn_room_jsonl_01:syn_j_101")
            self.assertTrue(deleted.get("deleted"))
            st = f_generic.stat()
            os.utime(f_generic, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000))
            rc5, out5, _raw5, err5 = wb.run_sync_inbox_cli()
            self.assertEqual(rc5, 0, err5)
            self.assertEqual(out5, {"status": "ok", "ingest": {"created": 0, "updated": 0, "existing": 5}})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 12)

    def test_missing_sibling_reports_degraded_while_still_syncing_accessible_inbox_and_sibling(self) -> None:
        with _IsolatedHubWorkbench() as wb:
            dir_ok = wb.base / "sibling_accessible"
            dir_missing = wb.base / "sibling_missing_secret_marker"
            dir_ok.mkdir()
            dir_missing.mkdir()
            (dir_ok / "ok_old.jsonl").write_bytes(_make_old_generic_jsonl(id_prefix="syn_sib"))

            inbox_dir = default_chat_inbox_dir(wb.data_dir)
            save_chat_allowlist(
                inbox_dir / "chat_allowlist.json",
                {
                    "self_names": ["SynOwnerAlpha"],
                    "watch_dirs": [str(dir_ok), str(dir_missing)],
                },
            )
            (inbox_dir / "inbox_old.zip").write_bytes(_make_old_zip_bundle(id_prefix="syn_inb"))

            # Delete one selected sibling directory before sync.
            shutil.rmtree(dir_missing)

            rc, out, raw_out, err = wb.run_sync_inbox_cli()
            self.assertEqual(rc, 0, err)
            # Accessible sibling (5) + accessible inbox ZIP (5) were both synced!
            self.assertEqual(out["status"], "degraded")
            self.assertEqual(out["ingest"], {"created": 10, "updated": 0, "existing": 0})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 10)
            self.assertNotIn("sibling_missing_secret_marker", raw_out + err)

            # Replacing missing sibling with a symlink also reports degraded without ingesting symlink target.
            real_target = wb.base / "symlink_outside"
            real_target.mkdir()
            (real_target / "symlink_extra.jsonl").write_bytes(
                _make_old_standard_jsonl(session_id="syn_room_symlink")
            )
            dir_missing.symlink_to(real_target)
            rc2, out2, raw2, err2 = wb.run_sync_inbox_cli()
            self.assertEqual(rc2, 0, err2)
            self.assertEqual(out2["status"], "degraded")
            self.assertEqual(out2["ingest"], {"created": 0, "updated": 0, "existing": 0})
            self.assertEqual(len(wb.store.list_raw(sources=["wechat"], limit=100, agent=False)), 10)
            self.assertNotIn("sibling_missing_secret_marker", raw2 + err2)

    def test_canonical_drift_fails_before_posting_sync_to_old_directories(self) -> None:
        with _IsolatedHubWorkbench(install_plugin=True) as wb:
            dir_legacy = wb.base / "legacy_dir_marker"
            dir_canon = wb.base / "canon_dir_marker"
            dir_legacy.mkdir()
            dir_canon.mkdir()
            (dir_legacy / "legacy_old.jsonl").write_bytes(
                _make_old_generic_jsonl(session_id="syn_room_leg", owner_alias="SynLegacyMe", id_prefix="syn_leg")
            )
            (dir_canon / "canon_old.jsonl").write_bytes(
                _make_old_generic_jsonl(session_id="syn_room_can", owner_alias="SynCanonMe", id_prefix="syn_can")
            )

            allowlist_path = default_chat_inbox_dir(wb.data_dir) / "chat_allowlist.json"
            save_chat_allowlist(
                allowlist_path,
                {"self_names": ["SynLegacyMe"], "watch_dirs": [str(dir_legacy)]},
            )

            # First plugin action migrates legacy -> canonical and ingests 5 messages from dir_legacy.
            code1, act1 = wb.run_plugin_action()
            self.assertEqual(code1, 200)
            self.assertEqual((act1["ok"], act1["status"], act1["created"]), (True, "ok", 5))
            self.assertEqual(len(wb.captured_sync_bodies), 1)
            self.assertEqual(wb.captured_sync_bodies[0], {"collector": "chat"})

            # Owner switches canonical watch_dirs to dir_canon (removing dir_legacy) via Workbench plugin API.
            cfg_code, cfg_res = wb.post_json(
                "/api/plugins/rawmemory-connector-wechat/config",
                {"config": {"watch_dirs": [str(dir_canon)], "self_names": ["SynCanonMe"]}},
            )
            self.assertEqual((cfg_code, cfg_res["ok"]), (200, True))
            legacy_before = allowlist_path.read_text(encoding="utf-8")

            # Drop a new file into the removed legacy directory; drift guard must prevent posting sync!
            (dir_legacy / "after_removal.jsonl").write_bytes(
                _make_old_standard_jsonl(session_id="syn_room_removed")
            )

            code2, act2 = wb.run_plugin_action()
            self.assertEqual(code2, 200)
            self.assertEqual((act2["ok"], act2["status"], act2["created"]), (False, "error", 0))
            # Zero new POSTs to /api/channels/sync occurred.
            self.assertEqual(len(wb.captured_sync_bodies), 1)
            # Legacy file untouched and removed directory's new file was NOT ingested.
            self.assertEqual(allowlist_path.read_text(encoding="utf-8"), legacy_before)
            self.assertEqual(load_chat_allowlist(allowlist_path)["watch_dirs"], [str(dir_legacy)])
            sessions = {
                (r.get("context") or {}).get("session_id")
                for r in wb.store.list_raw(sources=["wechat"], limit=100, agent=False)
            }
            self.assertEqual(sessions, {"syn_room_leg"})
            self.assertNotIn("legacy_dir_marker", json.dumps(act2))
            self.assertNotIn("canon_dir_marker", json.dumps(act2))

    def test_workbench_legacy_exclusion_addition_does_not_false_trigger_drift(self) -> None:
        with _IsolatedHubWorkbench() as wb:
            selected_dir = wb.base / "shared_dir"
            selected_dir.mkdir()
            (selected_dir / "allowed.jsonl").write_bytes(
                _make_old_generic_jsonl(session_id="syn_room_keep", id_prefix="syn_kp")
            )
            (selected_dir / "excluded.jsonl").write_bytes(
                _make_old_standard_jsonl(session_id="syn_room_drop")
            )

            allowlist_path = default_chat_inbox_dir(wb.data_dir) / "chat_allowlist.json"
            save_chat_allowlist(
                allowlist_path,
                {"self_names": ["SynOwnerAlpha"], "watch_dirs": [str(selected_dir)]},
            )
            canonical_path = wb.data_dir / "plugin_configs" / "rawmemory-connector-wechat.json"
            canonical_path.parent.mkdir(parents=True)
            canonical_path.write_text(
                json.dumps({"self_names": ["SynOwnerAlpha"], "watch_dirs": [str(selected_dir)]}),
                encoding="utf-8",
            )
            # Simulate Workbench writing a new session exclusion to legacy chat_allowlist.json only.
            save_chat_allowlist(
                allowlist_path,
                {
                    "self_names": ["SynOwnerAlpha"],
                    "watch_dirs": [str(selected_dir)],
                    "exclude_sessions": ["syn_room_drop"],
                },
            )

            rc, out, _raw, err = wb.run_sync_inbox_cli()
            self.assertEqual(rc, 0, err)
            self.assertEqual(out, {"status": "ok", "ingest": {"created": 5, "updated": 0, "existing": 0}})
            sessions = {
                (r.get("context") or {}).get("session_id")
                for r in wb.store.list_raw(sources=["wechat"], limit=100, agent=False)
            }
            self.assertEqual(sessions, {"syn_room_keep"})


if __name__ == "__main__":
    unittest.main(verbosity=2)
