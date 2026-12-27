"""Run with the Raw Memory development environment on macOS. No account or screen access needed."""
from __future__ import annotations

import json
import os
import platform
import subprocess
import sys
import tempfile
import threading
from collections import Counter
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROUTE = "/api/v2/events/batch"


def build_probe(root: Path) -> Path:
    src = HERE.parent / "Sources/WeChatConnectorHelper"
    binary = root / "ControlledCapture"
    subprocess.run([
        "xcrun", "swiftc", "-target", f"{platform.machine()}-apple-macos14.0", "-parse-as-library",
        *(p for p in sorted(src.glob("*.swift")) if p.name != "main.swift"),
        HERE / "ControlledCapture.swift", "-o", binary,
    ], check=True)
    return binary


def verify(root: Path, binary: Path) -> None:
    # Scope every write, including any optional Workbench caches, to a synthetic home.
    for key in list(os.environ):
        if key.startswith(("RAW_MEMORY_", "CONTEXT_HUB_", "XDG_")):
            del os.environ[key]
    os.environ["HOME"] = str(root)
    from context_collectors.chat import parse_chat_export_file
    from context_eval.workbench import create_workbench_app
    from context_hub.mobile_export import export_mobile_snapshot
    from context_hub.store import HubStore
    from fastapi.testclient import TestClient

    data = root / "data"
    store = HubStore(data)
    client = TestClient(create_workbench_app(data))
    deliveries = []
    paths = []

    class Relay(BaseHTTPRequestHandler):
        def log_message(self, *_args) -> None:
            pass

        def do_POST(self) -> None:
            paths.append(self.path)
            if self.path != ROUTE:
                self.send_error(400)
                return
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            deliveries.append([e["provenance"]["source_id"] for e in body["events"]])
            if len(deliveries) == 1:
                self.send_error(503)
                return
            if len(deliveries) == 2:
                self.send_response(307)
                self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/forbidden")
                self.end_headers()
                return
            if len(deliveries) == 3:
                status, content = 201, b'{"created":1}'
            else:
                response = client.post(ROUTE, json=body)
                status, content = response.status_code, response.content
                assert status == 201, status
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(content)))
            self.end_headers()
            self.wfile.write(content)

    with HTTPServer(("127.0.0.1", 0), Relay) as http:
        thread = threading.Thread(target=http.serve_forever, daemon=True)
        thread.start()
        try:
            subprocess.run([binary, f"http://127.0.0.1:{http.server_port}"], check=True, timeout=120)
        finally:
            http.shutdown()
            thread.join()
    assert paths == [ROUTE] * 7
    assert deliveries[:4] == [deliveries[0]] * 4
    assert [len(ids) for ids in deliveries] == [3, 3, 3, 3, 1, 2, 1]
    private = store.list_raw(agent=False, sources=["wechat"])
    counts = Counter(item["body_text"] for item in private)
    assert counts == {"APPLE ALPHA": 3, "BLUE BERRY": 1, "PLUM PEAR": 1, "GREEN MELON": 1, "SYNTHETIC FIG": 1}, counts
    assert [e["kind"] for e in private if e["body_text"] == "SYNTHETIC FIG"] == ["notification_message"]

    history = root / "fixture.csv"
    history.write_text(
        "时间,发送者,类型,内容\n"
        "2026-11-26 15:00:00,虚构测试甲,文本,合成历史青苹果\n"
        "2026-11-26 15:01:00,我,文本,合成历史黄香蕉\n", encoding="utf-8-sig",
    )
    for expected in [2, 0]:
        batch = parse_chat_export_file(history, platform_hint="wechat")
        assert len(batch) == 2
        result = store.ingest_batch(batch)
        assert result["created"] == expected and result["existing"] == 2 - expected, result
    owner = store.list_raw(agent=False, sources=["wechat"])
    assert len(owner) == 9
    assert not store.list_raw(agent=True, sources=["wechat"])
    for item in owner:
        store.remember_from_agent(
            title="Synthetic " + item["id"], body=item["body_text"], kind="fact",
            evidence_ids=[item["id"]], author="owner", allow_local_only=True,
        )
    assert len(store.list_memories(agent=False)) == 9
    assert not store.list_memories(agent=True)
    markers = [*counts, "合成历史", "DRAFT HIDDEN", "SIDEBAR OTHER", "ORCHARD ROOM"]
    mobile = root / "mobile"
    export_mobile_snapshot(store, mobile)
    for marker in markers:
        pack = store.get_context_pack(query=marker, agent=True)
        assert pack.pop("query") == marker  # input echo, not retrieved content
        assert not any(pack[key] for key in ("memories", "episodes", "raw_evidence"))
        assert marker not in json.dumps(pack, ensure_ascii=False)
        for file in mobile.rglob("*"):
            if file.is_file():
                assert marker.encode() not in file.read_bytes()
    # Grant only the simulated live conversation. History from another source ID must stay private.
    session_id = private[0]["context"]["session_id"]
    for allow, visible in [(True, 7), (False, 0)]:
        reply = client.post("/api/channels/chat/allowlist",
                            json={"session_id": session_id, "source": "wechat", "allow": allow})
        assert reply.status_code == 200 and reply.json()["updated_messages"] == 7
        assert len(store.list_raw(agent=True, sources=["wechat"])) == visible
        assert len(store.list_memories(agent=True)) == visible
        pack = store.get_context_pack(query="APPLE ALPHA", agent=True)
        assert ("APPLE ALPHA" in pack["rendered_markdown"]) is allow
        export_mobile_snapshot(store, mobile)
        mirror = b"".join(p.read_bytes() for p in mobile.rglob("*") if p.is_file())
        assert (b"APPLE ALPHA" in mirror) is allow
        assert "合成历史".encode() not in mirror
    print("Scoped grant + revoke: agent-visible 0 -> 7 -> 0, mobile refreshed, archive excluded")
    print("Hub counts 6 visible + 1 notification + 2 history, 9 owner memories, 0 Agent, 0 exported markers")
    print("Retries 503 / redirect blocked / short ACK / success, replay=0, second history import=0")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Run without -O so checks execute")
    with tempfile.TemporaryDirectory() as d:
        directory = Path(d).resolve()  # canonical path bypasses the macOS /var alias
        probe = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else build_probe(directory)
        verify(directory, probe)
