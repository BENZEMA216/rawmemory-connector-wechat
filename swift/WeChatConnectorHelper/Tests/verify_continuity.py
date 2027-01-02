"""Generated frames → isolated loopback Workbench → archive replay. No running app needed."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from verify import HERE, ROUTE, build_probe


def verify(root: Path, binary: Path) -> None:
    for key in list(os.environ):
        if key.startswith(("RAW_MEMORY_", "CONTEXT_HUB_", "XDG_")):
            del os.environ[key]
    os.environ.update(HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root), CONTEXT_HUB_DEVICE_ID="test-mac")
    from context_eval.workbench import create_workbench_app
    from context_hub.store import HubStore
    from fastapi.testclient import TestClient

    def scene(action: str) -> None:
        data = root / action
        expected = {"single": 1, "mixedRetry": 4, "shortNeighbor": 2}.get(action, 3)
        store = HubStore(data)
        app = create_workbench_app(data, enable_plugin_scheduler=False, allow_collector_probes=False)
        client = TestClient(app)
        deliveries, replies = [], []

        class Relay(BaseHTTPRequestHandler):
            def log_message(self, *_args) -> None:
                pass

            def do_POST(self) -> None:
                assert self.path == ROUTE
                events = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["events"]
                for event in events:
                    event["device_id"] = "test-mac"
                deliveries.append(events)
                if (action in ("retry", "mixedRetry") and len(deliveries) == 2) or (
                    action == "busyInitial" and len(deliveries) == 1
                ):
                    self.send_error(503)
                    return
                body = {"events": events}
                if action == "existing" and len(deliveries) == 1:
                    assert client.post(ROUTE, json=body).json()["created"] == 3
                response = client.post(ROUTE, json=body)
                assert response.status_code == 201, response.status_code
                replies.append(response.json())
                self.send_response(201)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(response.content)))
                self.end_headers()
                self.wfile.write(response.content)

        def invoke(which: str) -> None:
            subprocess.run([binary, data, f"http://127.0.0.1:{http.server_port}", which], check=True, timeout=80)

        def update_check() -> str:
            rows = store.list_raw(agent=False, sources=["wechat"])
            assert len(rows) == expected
            candidate, = [r for r in rows if r["body_text"] == "First sample ready"]
            assert candidate["actor"] == "Quartz"
            assert candidate["context"]["sender_evidence"] == "later_label"
            assert candidate["t_start"] == deliveries[0][0]["t_start"]
            assert candidate["privacy"]["tier"] == "local_only" and candidate["privacy"]["locked"]
            assert not any(e["id"] == candidate["id"] for e in store.list_raw(agent=True, sources=["wechat"]))
            return candidate["id"]

        with HTTPServer(("127.0.0.1", 0), Relay) as http:
            thread = threading.Thread(target=http.serve_forever, daemon=True)
            thread.start()
            try:
                if action == "withdraw":
                    invoke("initial")
                    store.delete_raw(replies[0]["event_ids"][0])
                    invoke("afterControl")
                    assert len(store.list_raw(agent=False, sources=["wechat"])) == 2
                elif action == "pause":
                    invoke("initial")
                    (data / "privacy_pause_history.json").write_text('{"intervals": []}')
                    invoke("afterControl")
                    assert len(store.list_raw(agent=False, sources=["wechat"])) == 3
                else:
                    invoke(action)
                if action in ("name", "retry", "priorBanner", "priorBubble", "busyInitial", "mixedRetry", "single", "shortNeighbor"):
                    assert len(replies) == (3 if action == "mixedRetry" else 2)
                    assert replies[-1]["created"] == 0 and replies[-1]["updated"] == 1
                    assert replies[0]["event_ids"][0] == replies[-1]["event_ids"][0] == update_check()
                    if action == "mixedRetry":
                        assert len(deliveries) == 4 and deliveries[1] == deliveries[2]
                        assert replies[1]["created"] == 1
                    if action == "busyInitial":
                        assert len(deliveries) == 3 and deliveries[0] == deliveries[1]
                    assert deliveries[0][0]["provenance"]["source_id"] == deliveries[-1][0]["provenance"]["source_id"]
                    assert not any("avatar" in k for batch in deliveries for e in batch for k in e["context"])
                    if action not in ("single", "shortNeighbor"):
                        invoke("revisit")
                    rid = update_check()
                    store.rebuild_from_l0()
                    assert update_check() == rid
                    store.delete_raw(rid)
                    if action not in ("single", "shortNeighbor"):
                        invoke("revisit")
                    assert len(store.list_raw(agent=False, sources=["wechat"])) == expected - 1
                if action == "existing":
                    assert len(deliveries) == 1 and replies[0]["existing"] == 3
                    assert any(r["actor"] == "peer" for r in store.list_raw(agent=False, sources=["wechat"]))
                if action == "similarNames":
                    assert len(replies) == 1 and replies[0]["created"] == 4
                    assert len(set(replies[0]["event_ids"])) == 4
                    wanted = ["冬青—周末 5月8号", "冬青一周末 5月8号", "新 8", "新8"]
                    assert [ev["actor"] for ev in deliveries[0]] == wanted
                    names_by_id = dict(zip(replies[0]["event_ids"], wanted, strict=True))
                    for replay in [False, True]:
                        if replay:
                            store.rebuild_from_l0()
                        saved = store.list_raw(agent=False, sources=["wechat"])
                        assert len(saved) == 4 and {row["id"]: row["actor"] for row in saved} == names_by_id
                        assert {row["body_text"] for row in saved} == {"Ready to check"}
                        assert all(row["privacy"]["tier"] == "local_only" for row in saved)
                        assert not store.list_raw(agent=True, sources=["wechat"])
                if action in ("smallGroup", "presentation"):
                    title = "家" if action == "smallGroup" else "🌻\ufe0f手工小组"
                    assert len(replies) == 1 and replies[0]["created"] == 1
                    for replay in [False, True]:
                        if replay:
                            store.rebuild_from_l0()
                        row, = store.list_raw(agent=False, sources=["wechat"])
                        assert row["context"]["is_group"] and row["context"]["session_name"] == title
                        if action == "presentation":
                            assert row["privacy"]["locked"]
                            assert row["context"]["session_id"] == deliveries[0][0]["context"]["session_id"]
                        assert row["actor"] == "Quartz" and row["privacy"]["tier"] == "local_only"
                        assert not store.list_raw(agent=True, sources=["wechat"])
                if action in ("separator", "pictograph"):
                    assert len(replies) == 3 and replies[-1]["updated"] == 1
                    assert [len(batch) for batch in deliveries] == [2, 1, 1]
                    if action == "pictograph":
                        assert all(ev["context"]["session_name"] == "🌻手工小组" for batch in deliveries for ev in batch)
                    assert all(ev["privacy"]["tier"] == "local_only" and ev["privacy"]["locked"]
                               for batch in deliveries for ev in batch)
                    assert all(ev["context"]["session_id"] == deliveries[0][0]["context"]["session_id"]
                               for batch in deliveries for ev in batch)
                    assert not store.list_raw(agent=True, sources=["wechat"])
                    rid = update_check()
                    store.rebuild_from_l0()
                    assert update_check() == rid and not store.list_raw(agent=True, sources=["wechat"])
                if action == "title":
                    assert len(deliveries) == 2 and [len(b) for b in deliveries] == [2, 1]
                    saved, = [e for e in store.list_raw(agent=False, sources=["wechat"])
                              if e["body_text"] == "Third review tomorrow"]
                    assert saved["context"]["title_evidence"] == "confirmed_across_gap"
                    assert saved["privacy"]["tier"] == "local_only" and saved["privacy"]["locked"]
                if action == "switch":
                    assert len(deliveries) == 1 and len(store.list_raw(agent=False, sources=["wechat"])) == 2
            finally:
                http.shutdown()
                thread.join()
        client.close()
        store.close()
        print(f"{action} OK", flush=True)

    for action in ("withdraw", "pause", "name", "retry", "existing", "title", "switch",
                   "priorBanner", "priorBubble", "busyInitial", "mixedRetry", "single", "shortNeighbor", "separator", "pictograph",
                   "smallGroup", "similarNames", "presentation"):
        scene(action)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("Run without -O so checks execute")
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        verify(root, build_probe(root, "ContinuityProbe", HERE / "WeChatConnectorHelperTests/ContinuityScene.swift"))
