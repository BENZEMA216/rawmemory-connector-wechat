"""Synthetic window → real isolated Hub → owner viewer and cold rebuild on macOS."""
from __future__ import annotations

import argparse
import json
import os
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify import HERE, ROUTE, build_probe

PLUGIN = "rawmemory-connector-wechat"
REPO = HERE.parents[2]


def verify(home: Path, probe: Path, preview: Path | None):
    for key in list(os.environ):
        if key.startswith(("RAW_MEMORY_", "CONTEXT_HUB_", "XDG_")):
            del os.environ[key]
    os.environ.update(HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home), CONTEXT_HUB_DEVICE_ID="test-mac")
    from context_eval.workbench import create_workbench_app
    from context_hub.personal_mode import set_mode
    from context_hub.store import HubStore
    from fastapi.testclient import TestClient

    def scenario(action):
        fixture = home / action
        hub = fixture / ".local/share/context-hub-v2"
        plugin = hub / "plugins" / PLUGIN
        plugin.mkdir(parents=True)
        (hub / ".only-fixtures").touch()
        for directory in ("maintenance", "scripts"):
            (plugin / directory).mkdir()
            for f in (REPO / directory).glob("*.py"):
                if not f.name.startswith("test_"):
                    shutil.copyfile(f, plugin / directory / f.name)
        python = hub / "runtime/bin/python"
        python.parent.mkdir(parents=True)
        # The test helper is compiled into the private fixture. Point this
        # fixture interpreter at the temporary home, without a production bypass.
        python.write_text("#!/bin/sh\nexport HOME=" + shlex.quote(str(fixture))
                          + "\nexport CONTEXT_HUB_DEVICE_ID=test-mac\nexec "
                          + shlex.quote(sys.executable) + ' "$@"\n')
        python.chmod(0o700)
        executable = plugin / "bin/wechat-connector-helper"
        executable.parent.mkdir()
        shutil.copy2(probe, executable)
        executable.chmod(0o700)
        (hub / "plugins/plugins_state.json").write_text(json.dumps({"enabled": {PLUGIN: True}}))
        config = hub / "plugin_configs" / (PLUGIN + ".json")
        config.parent.mkdir(exist_ok=True)
        options = {"group_recall_enabled": action != "disabled", "ocr_capture_all_local_only": True,
                   "notif_capture_all_local_only": True, "ambient_notif_enabled": True}
        if action == "watched":
            options = {"group_recall_enabled": True, "ambient_watch_titles": ["Marble Studio"]}
        if action == "literal":
            options = {
                "group_recall_enabled": True,
                "ambient_watch_titles": ["研发群（核心）", "项目组：2026", "产品，设计", "测试\u3000群",
                                         "产品×设计", "协作…小组", "产品×设计\u3000一组"],
                "allow_sessions": ["研发群(核心)", "项目组:2026", "产品,设计", "测试 群", "产品设计", "协作...小组", "产品设计 一组"],
                "default_allowed_tier": "shareable",
            }
        config.write_text(json.dumps(options))
        set_mode(hub, True)
        ledger = hub / "plugin_state" / PLUGIN / "sender_links.json"
        store = HubStore(hub)
        app = create_workbench_app(hub, enable_plugin_scheduler=False, allow_collector_probes=False)
        client = TestClient(app)
        attempts = []

        class Relay(BaseHTTPRequestHandler):
            def log_message(self, *_args):
                pass

            def do_GET(self):
                assert action == "literal" and self.path == "/api/channels/chat/sessions/known?source=wechat"
                response = client.get(self.path)
                assert response.status_code == 200
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(response.content)))
                self.end_headers()
                self.wfile.write(response.content)

            def do_POST(self):
                assert self.path == ROUTE
                payload = self.rfile.read(int(self.headers["Content-Length"]))
                for key in (b"avatar", b"sender_links", b"learningAvatar", b"labelIssue", b"ocr_sender_"):
                    assert key not in payload
                events = json.loads(payload)["events"]
                expected = (["peer", "Quartz", "Quartz"], ["Quartz"], ["Mica"])
                if action == "literal":
                    names = [e["context"]["session_name"] for e in events]
                    assert sorted(names) == sorted(options["ambient_watch_titles"])
                else:
                    assert [e["actor"] for e in events] == expected[len(attempts)]
                if attempts and action != "literal":
                    assert events[0]["kind"] == "notification_message"
                    assert events[0]["context"]["is_group"] is True
                for item in events:
                    item["device_id"] = "test-mac"
                    assert item["privacy"]["tier"] == "local_only" and item["privacy"]["locked"]
                attempts.append(len(events))
                if action == "error":
                    self.send_error(500)
                    return
                if action == "mixed":
                    assert client.post(ROUTE, json={"events": events[:1]}).json()["created"] == 1
                response = client.post(ROUTE, json={"events": events})
                assert response.status_code == 201
                if action == "disableDuringDelivery":
                    config.write_text(json.dumps(options | {"group_recall_enabled": False}))
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(response.content)))
                self.end_headers()
                self.wfile.write(response.content)

        def run(mode, *args):
            cmd = [executable, hub, f"http://127.0.0.1:{http.server_port}", mode, *args]
            completed = subprocess.run(cmd, capture_output=True, timeout=60, check=False)
            assert not completed.stdout
            if completed.returncode:
                fail = [x for x in completed.stderr.splitlines() if b"verification failed at line" in x]
                raise AssertionError((action, mode, completed.returncode, fail))

        def rows():
            assert store.list_raw(agent=True, sources=["wechat"]) == []
            records = store.list_raw(agent=False, sources=["wechat"])
            assert all(x["privacy"]["tier"] == "local_only" and x["privacy"]["locked"] for x in records)
            return sorted((x["id"], x["actor"], x["privacy"]["tier"], x["body_text"]) for x in records)

        with HTTPServer(("127.0.0.1", 0), Relay) as http:
            thread = threading.Thread(target=http.serve_forever, daemon=True)
            thread.start()
            try:
                run(action)
                original = rows()
                if action == "literal":
                    assert attempts == [7, 7, 7] and len(original) == 21
                    store.rebuild_from_l0()
                    assert original == rows()
                    assert not ledger.exists()
                else:
                    assert attempts == [3] and len(original) == (0 if action == "error" else 3)
                if action in ("learn", "dark", "watched"):
                    binary = ledger.read_bytes()
                    assert not any(x in binary for x in (b"Quartz", b"Marble", b"sample", b"ocr:", b"wx_amb_"))
                    assert ledger.stat().st_mode & 0o777 == 0o600
                    assert len(json.loads(binary)["rows"]) == 3
                    run("review", *([preview] if preview and action == "learn" else []))
                    assert original == rows()
                    store.rebuild_from_l0()
                    assert original == rows()
                    run("review")
                    run("forget")
                    assert not ledger.exists()
                    run("cleared")
                    assert original == rows()
                    run("banner")
                    run("conflict")
                    assert len(rows()) == 5 and attempts == [3, 1, 1]
                    assert not ledger.exists()
                else:
                    assert not ledger.exists()
            finally:
                http.shutdown()
                thread.join()
                client.close()
                store.close()
        print(action + " OK", flush=True)

    for action in ("disabled", "error", "mixed", "disableDuringDelivery", "learn", "dark", "watched", "literal"):
        scenario(action)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O so checks execute")
    parser = argparse.ArgumentParser()
    parser.add_argument("--preview", type=Path, help="Optional PNG of an offscreen synthetic fixture")
    args = parser.parse_args()
    # Use a real, non-symlinked temporary home. macOS normalizes /private/var
    # differently in Foundation, proc_pidpath and pathlib.
    with tempfile.TemporaryDirectory(dir=Path.home() / "Library/Caches") as temp:
        root = Path(temp).resolve()
        verify(root, build_probe(root, "GroupRecallProbe", HERE / "WeChatConnectorHelperTests/ContinuityScene.swift"),
               args.preview)
