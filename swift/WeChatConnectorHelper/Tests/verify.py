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


def build_probe(root: Path, name: str = "ControlledCapture", *fixtures: Path) -> Path:
    src = HERE.parent / "Sources/WeChatConnectorHelper"
    binary = root / name
    subprocess.run([
        "xcrun", "swiftc", "-target", f"{platform.machine()}-apple-macos14.0", "-parse-as-library",
        *(p for p in sorted(src.glob("*.swift")) if p.name != "main.swift"),
        *fixtures, HERE / f"{name}.swift", "-o", binary,
    ], check=True)
    return binary


def verify(root: Path, binary: Path) -> None:
    # Scope every write, including any optional Workbench caches, to a synthetic home.
    for key in list(os.environ):
        if key.startswith(("RAW_MEMORY_", "CONTEXT_HUB_", "XDG_")):
            del os.environ[key]
    os.environ.update(HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root))
    from context_collectors.chat import parse_chat_export_file
    from context_eval.workbench import create_workbench_app
    from context_hub.api import create_app
    from context_hub.delivery import external_delivery
    from context_hub.mobile_export import export_mobile_snapshot
    from context_hub.store import HubStore, HubStoreError
    from fastapi.testclient import TestClient

    data = root / "data"
    store = HubStore(data)
    client = TestClient(create_workbench_app(data, enable_plugin_scheduler=False, allow_collector_probes=False))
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

    # Choosing a title is capture consent, not a grant to an Agent.
    assert len({e["context"]["session_id"] for e in private}) == 1
    assert all(e["privacy"]["tier"] == "local_only" and e["privacy"]["locked"] for e in private)
    assert not store.list_raw(agent=True, sources=["wechat"])
    history = root / "fixture.csv"
    history.write_text(
        "时间,发送者,类型,内容\n"
        "2026-11-26 15:00:00,虚构测试甲,文本,合成历史青苹果\n"
        "2026-11-26 15:01:00,我,文本,合成历史黄香蕉\n", encoding="utf-8-sig",
    )
    for expected in [2, 0]:
        batch = parse_chat_export_file(history, platform_hint="wechat", manual_import=True, require_complete=True)
        assert len(batch) == 2
        result = store.ingest_batch(batch)
        assert result["created"] == expected and result["existing"] == 2 - expected, result
    owner = store.list_raw(agent=False, sources=["wechat"])
    assert len(owner) == 9
    assert all(e["privacy"].get("device_bound") is True for e in owner)
    imported = [e for e in owner if e["kind"] == "message"]
    assert len(imported) == 2 and all(e["privacy"]["tier"] == "shareable" for e in imported)
    history_id = imported[0]["context"]["session_id"]
    assert history_id != private[0]["context"]["session_id"]
    assert not parse_chat_export_file(history, platform_hint="wechat", manual_import=True,
                                      allowlist={"exclude_sessions": [history_id]})

    # Locked evidence cannot be turned into shared Markdown, even by a
    # legacy caller that supplies allow_local_only. Never write raw IDs into text.
    def remember(item, serial):
        store.remember_from_agent(
            title=f"Synthetic observation {serial}", body=item["body_text"], kind="fact",
            evidence_ids=[item["id"]], author="owner", allow_local_only=True,
        )

    for index, item in enumerate(private):
        try:
            remember(item, index)
        except HubStoreError as err:
            assert err.status == 403
        else:
            raise AssertionError("Locked conversation entered shared Markdown")
    assert not store.list_memories(agent=False)
    for index, item in enumerate(imported):
        remember(item, index)
    assert len(store.list_memories(agent=False)) == 2

    # Workbench no longer supports the old whole-session permission switch.
    # Use the Hub's owner-only per-event endpoint and a distinct device token.
    hub = create_app(data, allow_loopback_owner=False)
    api = TestClient(hub)
    device = {"Authorization": "Bearer " + hub.state.agent_token}
    owner_auth = {"Authorization": "Bearer " + hub.state.owner_token}
    chosen, = [e for e in private if e["kind"] == "notification_message"]
    path = f"/api/v2/events/{chosen['id']}"
    markers = [*counts, "合成历史", "DRAFT HIDDEN", "SIDEBAR OTHER", "ORCHARD ROOM"]
    mobile = root / "mobile"

    def pack_text(query: str) -> str:
        pack = store.get_context_pack(query=query, agent=True)
        assert pack.pop("query") == query
        return json.dumps(pack, ensure_ascii=False)

    def check_audience(granted: bool) -> None:
        expected = {e["id"] for e in imported}
        if granted:
            expected.add(chosen["id"])
        visible = store.list_raw(agent=True, sources=["wechat"])
        assert {e["id"] for e in visible} == expected
        assert all(e["privacy"].get("device_bound") is True for e in visible)
        cards = store.list_memories(agent=True)
        assert len(cards) == len(expected) and {m["evidence_ids"][0] for m in cards} == expected
        for e in owner:
            status = api.get(f"/api/v2/events/{e['id']}", headers=device).status_code
            assert status == (200 if e["id"] in expected else 404)
        assert "合成历史" in pack_text("合成历史")
        assert ("SYNTHETIC FIG" in pack_text("SYNTHETIC FIG")) is granted
        blocked = set(markers) - {"合成历史"}
        if granted:
            blocked -= {"SYNTHETIC FIG", "ORCHARD ROOM"}
        for marker in markers:
            result = pack_text(marker)
            assert not any(text in result for text in blocked)
        # Even a per-event owner grant leaves the device ceiling intact.
        with external_delivery():
            assert not store.list_raw(agent=True, sources=["wechat"])
            assert not store.list_memories(agent=True)
            for marker in markers:
                result = pack_text(marker)
                assert not any(m in result for m in markers)
        export_mobile_snapshot(store, mobile)
        mirror = b"".join(p.read_bytes() for p in mobile.rglob("*") if p.is_file())
        assert not any(m.encode() in mirror for m in markers)

    for allow in (True, False):
        reply = client.post("/api/channels/chat/allowlist", json={
            "session_id": chosen["context"]["session_id"], "source": "wechat", "allow": allow,
        })
        assert reply.status_code == 410
        assert len(store.list_raw(agent=True, sources=["wechat"])) == 2
    assert api.patch(path + "/privacy", json={"tier": "shareable"}, headers=device).status_code == 403
    check_audience(False)
    assert api.patch(path + "/privacy", json={"tier": "shareable"}, headers=owner_auth).status_code == 200
    remember(chosen, 2)
    check_audience(True)
    assert api.patch(path + "/privacy", json={"tier": "local_only"}, headers=owner_auth).status_code == 200
    check_audience(False)
    api.close()
    client.close()
    store.close()
    print("Scoped owner change: local Agent records and derived memories 2 -> 3 -> 2, external/mobile leaks=0")
    print("Hub counts 6 screen + 1 notification locked, 2 imported device-bound, 7 private Markdown writes denied")
    print("Legacy session controls=410, device self-grant=403, other conversations unchanged")
    print("Retries 503 / redirect blocked / short ACK / success, replay=0, second history import=0")


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Run without -O so checks execute")
    with tempfile.TemporaryDirectory() as d:
        directory = Path(d).resolve()  # canonical path bypasses the macOS /var alias
        probe = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else build_probe(directory)
        verify(directory, probe)
