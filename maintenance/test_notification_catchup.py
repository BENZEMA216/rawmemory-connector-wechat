"""Isolated offline tests for bounded automatic WeChat notification catch-up.

Uses only synthetic SQLite notification fixtures and disposable temporary Hub
directories. Never reads real OS notifications or owner data.
"""

from __future__ import annotations

import fcntl
import io
import json
import os
import plistlib
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing, redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import notification_catchup as catchup
import notification_plan as plan
import notification_source as source
import restore_notifications as restore
from context_hub.models import now_ms
from context_hub.personal_mode import set_mode
from context_hub.store import HubStore, HubStoreError

EXPECTED_CATCHUP_KEYS = frozenset(
    {
        "schema_version",
        "mode",
        "status",
        "reason",
        "fast_path",
        "receipt_written",
        "scanned",
        "in_window",
        "too_recent",
        "too_old",
        "eligible",
        "selected",
        "deferred",
        "created",
        "skipped",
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
    }
)


class CatchupTests(unittest.TestCase):
    def test_failed_ingest_before_validation_has_no_archive_and_retries_once(self):
        self.insert("中断后可以补回的通知", title="消息恢复测试房间")
        original = HubStore.ingest_event

        def interrupt(store, payload):
            original(store, payload)
            raise OSError("simulated interruption before commit")

        with patch.object(HubStore, "ingest_event", interrupt):
            failed = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(failed["created"], 0)
        self.assertFalse(self.store.list_raw(agent=False, sources=["wechat"]))
        self.assertFalse(any((self.hub / "raw").rglob("wechat.jsonl")))
        self.assertEqual(catchup.run_catchup(self.hub, now=self.now)["created"], 1)
        self.assertEqual(catchup.run_catchup(self.hub, now=self.now)["created"], 0)
        self.assertFalse(self.store.list_raw(agent=True, sources=["wechat"]))

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.hub = self.root / "hub"
        self.db = self.root / "db"
        self.store = HubStore(self.hub)
        self.addCleanup(self.store.close)
        set_mode(self.hub, True)

        self.canonical_config = self.hub / "plugin_configs" / f"{source.PLUGIN}.json"
        self.canonical_config.parent.mkdir(parents=True, exist_ok=True)
        self.write_canonical(
            {
                "ambient_notif_enabled": True,
                "notif_capture_all_local_only": True,
                "notification_catchup_enabled": True,
            }
        )

        self.plugins = self.hub / "plugins/plugins_state.json"
        self.plugins.parent.mkdir(parents=True, exist_ok=True)
        self.plugins.write_text(
            json.dumps(
                {
                    "enabled": {source.PLUGIN: True},
                    "daemon_desired": {source.PLUGIN: True},
                    "privacy_overrides": {source.PLUGIN: "shareable"},
                }
            )
        )

        with closing(sqlite3.connect(self.db)) as db:
            db.executescript(
                """
                CREATE TABLE app(app_id INTEGER, identifier TEXT);
                INSERT INTO app VALUES(1, 'com.tencent.xinWeChat'), (2, 'example.other');
                CREATE TABLE record(app_id INTEGER, data BLOB, delivered_date REAL);
                """
            )

        self.now = now_ms()
        self.when = self.now - 180_000
        self.i = 0
        self.mock_source = patch.object(source, "NOTIFICATIONS", self.db)
        self.mock_source.start()
        self.addCleanup(self.mock_source.stop)

    def test_prior_visible_recall_is_not_a_blanket_veto_on_later_messages(self):
        for i, (room, delta, trusted, observed_delta) in enumerate((
            ("新收录组", 245_000, True, 241_000),
            ("事后撤回组", -15_000, True, -16_000),
            ("同期撤回组", 23_000, True, 20_000),
            ("来源未知组", 260_000, False, 250_000),
            ("晚入库组", 260_000, True, -3000),
            ("先入库组", -3000, True, -3000),
        )):
            context = {"session_id": source.sid(room), "session_name": room, "is_group": True,
                       "recalled": True, "message_state": "recalled"}
            if trusted:
                context.update(capture_mode="apple_vision_ocr_native_app", evidence_type="visible_screen")
            self.store.ingest_event({
                "source": "wechat", "kind": "visible_message", "actor": "peer",
                "t_start": self.when - delta, "t_observed": self.when - observed_delta,
                "context": context, "content": {"text": "成员撤回了一条消息"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": f"observed-recall-{i}"}
            })
            self.insert("这次是新的议题", title=room, at_ms=self.when)
        self.history(name="先入库组", text="这次是新的议题", kind="visible_message",
                     at_ms=self.when, native="visible-new")
        result = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((result["created"], result["withdrawn"], result["recorded"]), (1, 4, 1))
        saved = [e for e in self.store.list_raw(agent=False, sources=["wechat"]) if e["kind"] == "notification_message"]
        self.assertEqual([e["context"]["session_name"] for e in saved], ["新收录组"])
        self.assertTrue(saved[0]["privacy"]["locked"])
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])

    def write_canonical(self, data: dict) -> None:
        self.canonical_config.write_text(json.dumps(data))

    def configure(self, **values) -> None:
        current = json.loads(self.canonical_config.read_text())
        self.write_canonical({**current, **values})

    def insert(
        self,
        text: str = "核对盒子数量",
        title: str = "实验房间",
        *,
        app: int = 1,
        at_ms: int | None = None,
        offset: int = 0,
        native: str | None = None,
        **extra,
    ) -> None:
        self.i += 1
        delivered_ms = (self.when + offset) if at_ms is None else at_ms
        req = {"titl": title, "body": text, "iden": native or f"case-{self.i}", **extra}
        payload = plistlib.dumps({"req": req}, fmt=plistlib.FMT_BINARY)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute(
                "INSERT INTO record VALUES(?, ?, ?)",
                (app, payload, delivered_ms / 1000 - source.APPLE_EPOCH),
            )
            db.commit()

    def history(
        self,
        *,
        sid: str | None = None,
        name: str = "实验房间",
        group: bool = False,
        actor: str = "peer",
        text: str = "核对盒子数量",
        at_ms: int | None = None,
        offset: int = 0,
        kind: str = "message",
        native: str = "fixture",
        store: HubStore | None = None,
    ) -> str:
        t_start = (self.when + offset) if at_ms is None else at_ms
        return (store or self.store).ingest_event(
            {
                "source": "wechat",
                "kind": kind,
                "actor": actor,
                "t_start": t_start,
                "context": {
                    "session_id": sid or source.sid(name),
                    "session_name": name,
                    "is_group": group,
                },
                "content": {"text": text},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-notification", "source_id": native},
            }
        )["event"]["id"]

    def catchup_dir(self) -> Path:
        return self.hub / "plugin_state" / source.PLUGIN / "catchup"

    def receipts(self) -> list[Path]:
        d = self.catchup_dir()
        if not d.exists():
            return []
        return sorted(d.glob("receipt-*.json"))

    def assert_contract(self, result: dict) -> None:
        self.assertEqual(set(result.keys()), EXPECTED_CATCHUP_KEYS)
        self.assertEqual(result["schema_version"], 1)
        self.assertEqual(result["mode"], "catchup")
        self.assertIsInstance(result["fast_path"], bool)
        self.assertIsInstance(result["receipt_written"], bool)
        for key in EXPECTED_CATCHUP_KEYS - {"schema_version", "mode", "status", "reason", "fast_path", "receipt_written"}:
            self.assertIs(type(result[key]), int)
            self.assertGreaterEqual(result[key], 0)

    def test_canonical_opt_in_default_off_and_strict_boolean(self):
        self.insert("私密正文", title="私密群")

        # Default off: key omitted.
        self.write_canonical({"ambient_notif_enabled": True, "notif_capture_all_local_only": True})
        with patch.object(source, "read_notifications", side_effect=AssertionError) as reader:
            res = catchup.run_catchup(self.hub, now=self.now)
            reader.assert_not_called()
        self.assert_contract(res)
        self.assertEqual((res["status"], res["reason"]), ("disabled", "catchup_disabled"))
        self.assertEqual(catchup.exit_code(res), 0)
        self.assertFalse(self.catchup_dir().exists())

        # Explicit False.
        self.configure(notification_catchup_enabled=False)
        with patch.object(source, "read_notifications", side_effect=AssertionError) as reader:
            res = catchup.run_catchup(self.hub, now=self.now)
            reader.assert_not_called()
        self.assertEqual((res["status"], res["reason"]), ("disabled", "catchup_disabled"))
        self.assertEqual(catchup.exit_code(res), 0)

        # Non-boolean truthy/invalid values fail closed as config_invalid.
        for bad in (1, "true", None, ["true"]):
            self.write_canonical(
                {
                    "ambient_notif_enabled": True,
                    "notif_capture_all_local_only": True,
                    "notification_catchup_enabled": bad,
                }
            )
            with patch.object(source, "read_notifications", side_effect=AssertionError) as reader:
                res = catchup.run_catchup(self.hub, now=self.now)
                reader.assert_not_called()
            self.assertEqual((res["status"], res["reason"]), ("config_invalid", "config_invalid"))
            self.assertEqual(catchup.exit_code(res), 1)

        # Legacy config alone never enables catch-up, while manual preview still works.
        self.canonical_config.unlink()
        legacy = self.hub / "inbox/chat/chat_allowlist.json"
        legacy.parent.mkdir(parents=True, exist_ok=True)
        legacy.write_text(
            json.dumps(
                {
                    "ambient_notif_enabled": True,
                    "notif_capture_all_local_only": True,
                    "notification_catchup_enabled": True,
                }
            )
        )
        with patch.object(source, "read_notifications", side_effect=AssertionError) as reader:
            res = catchup.run_catchup(self.hub, now=self.now)
            reader.assert_not_called()
        self.assertEqual((res["status"], res["reason"]), ("disabled", "canonical_config_missing"))
        self.assertEqual(restore.preview(self.hub)["eligible"], 1)

    def test_sync_inbox_normalized_boolean_respected_when_present(self):
        import sync_inbox

        self.insert("标准配置消息")
        original_norm = sync_inbox._normalize_plugin_config

        def norm_with_flag(data: dict) -> dict:
            cfg = original_norm(data)
            cfg["notification_catchup_enabled"] = data.get("notification_catchup_enabled", False) is True
            return cfg

        with patch.object(sync_inbox, "_normalize_plugin_config", side_effect=norm_with_flag):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["created"]), ("ok", 1))

        # If normalized config forces False even when raw JSON has True, catch-up stays off.
        self.insert("第二条消息", offset=5000)

        def norm_forced_off(data: dict) -> dict:
            cfg = original_norm(data)
            cfg["notification_catchup_enabled"] = False
            return cfg

        with patch.object(sync_inbox, "_normalize_plugin_config", side_effect=norm_forced_off):
            res_off = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_off["status"], res_off["reason"], res_off["created"]), ("disabled", "catchup_disabled", 0))

    def test_prerequisites_and_pause_stop_before_notification_access(self):
        self.insert("等待检查")

        # Personal mode off.
        set_mode(self.hub, False)
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("disabled", "personal_mode_off"))
        set_mode(self.hub, True)

        # Plugin disabled / daemon_desired False.
        self.plugins.write_text(json.dumps({"enabled": {source.PLUGIN: False}}))
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("disabled", "plugin_disabled"))
        self.plugins.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "daemon_desired": {source.PLUGIN: False}})
        )
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("disabled", "plugin_disabled"))
        self.plugins.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "daemon_desired": {source.PLUGIN: True}})
        )

        # Broad notifications off.
        self.configure(notif_capture_all_local_only=False)
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("disabled", "broad_notifications_disabled"))
        self.configure(notif_capture_all_local_only=True)

        # Active privacy pause.
        pause_file = self.hub / "privacy_pause.json"
        pause_file.write_text(json.dumps({"paused_until_ms": self.now + 600_000, "intervals": []}))
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("paused", "paused"))
        self.assertEqual(catchup.exit_code(res), 0)

        # Corrupt pause file.
        pause_file.write_text("{broken")
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"]), ("config_invalid", "config_invalid"))
        self.assertEqual(catchup.exit_code(res), 1)

    def test_window_bounds_60s_to_7d_and_maturation(self):
        self.insert("太新跳过", at_ms=self.now - catchup.MIN_AGE_MS + 1)
        self.insert("刚好六十秒", at_ms=self.now - catchup.MIN_AGE_MS)
        self.insert("刚好七天", at_ms=self.now - catchup.MAX_AGE_MS)
        self.insert("超过七天跳过", at_ms=self.now - catchup.MAX_AGE_MS - 1)

        res = catchup.run_catchup(self.hub, now=self.now)
        self.assert_contract(res)
        self.assertEqual(res["status"], "ok")
        self.assertEqual((res["scanned"], res["in_window"], res["too_recent"], res["too_old"]), (4, 2, 1, 1))
        self.assertEqual((res["eligible"], res["selected"], res["deferred"], res["created"]), (2, 2, 0, 2))
        self.assertTrue(res["receipt_written"])

        stored = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(stored, {"刚好六十秒", "刚好七天"})
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])

        # Advance clock by 2 seconds: the too_recent notice matures into the window
        # and is picked up (not skipped by fast-path).
        res2 = catchup.run_catchup(self.hub, now=self.now + 2_000)
        self.assertEqual((res2["status"], res2["fast_path"], res2["created"]), ("ok", False, 1))
        stored2 = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(stored2, {"刚好六十秒", "刚好七天", "太新跳过"})

    def test_outside_window_suppressor_evidence_recall_duplicate_native_and_redraw(self):
        # 1. Too-recent recall (including confusable middle dot & subtitle) suppresses in-window message.
        self.insert("群内原消息", title="星河·组", at_ms=self.now - 120_000)
        self.insert("撤回了一条消息", title="星河•组", at_ms=self.now - 15_000, subt="成员甲")

        # 2. A notice delivered a week after the recall cannot be its target.
        self.insert("另一会话消息", title="旧撤回群", at_ms=self.now - 120_000)
        self.insert("撤回了一条消息", title="旧撤回群", at_ms=self.now - catchup.MAX_AGE_MS - 60_000)

        # 3. Duplicate native ID shared with outside-window notice marks in-window notice ambiguous.
        self.insert("重号消息", title="重号群", at_ms=self.now - 120_000, native="dup-native")
        self.insert("旧重号", title="重号群", at_ms=self.now - catchup.MAX_AGE_MS - 120_000, native="dup-native")

        # 4. Too-recent redraw suppresses separate_delivery for an in-window identical notice.
        self.history(
            name="短答群",
            text="收到",
            kind="notification_message",
            at_ms=self.now - 60_500,
            native="live-banner-1",
        )
        self.insert("收到", title="短答群", at_ms=self.now - 150_000)
        self.insert("收到", title="短答群", at_ms=self.now - 61_000)
        self.insert("收到", title="短答群", at_ms=self.now - 59_000)  # too_recent redraw

        # 5. Control eligible message in unrelated chat.
        self.insert("唯一正常消息", title="正常房间", at_ms=self.now - 120_000)

        res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["created"], 2)
        self.assertEqual(res["withdrawn"], 1)
        self.assertEqual(res["ambiguous"], 1)
        self.assertEqual(res["possible_duplicate"], 1)
        self.assertEqual(res["recorded"], 1)
        texts = {
            r["content"]["text"]
            for r in self.store.list_raw(agent=False, sources=["wechat"])
            if r["provenance"]["source_id"].startswith(plan.PREFIX)
        }
        self.assertEqual(texts, {"唯一正常消息", "另一会话消息"})

    def test_prior_banner_or_live_recall_with_known_time_does_not_blacklist_room(self):
        self.insert("撤回了一条消息", title="样例一组", offset=-300_000)
        self.insert("会后总结已经发出", title="样例一组")
        self.insert("不能还原", title="样例二组")
        self.insert("撤回了一条消息", title="样例二组", offset=-30_000)
        self.insert("新会议通知", title="样例三组")
        self.store.ingest_event({
            "source": "wechat", "kind": "notification_message", "actor": "peer",
            "t_start": self.when - 180_000, "t_observed": self.when - 180_000,
            "context": {"session_id": source.sid("样例三组"), "session_name": "样例三组",
                        "recalled": True, "message_state": "recalled",
                        "capture_mode": "macos_notification_ax_native_app", "evidence_type": "os_notification"},
            "content": {"text": "成员撤回了一条消息"}, "privacy": {"tier": "local_only"},
            "provenance": {"connector": "wechat-notification", "source_id": "os-recall-example"},
        })
        res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["created"], res["withdrawn"], res["skipped"]), (2, 3, 3))
        saved = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])
                 if r["provenance"]["source_id"].startswith(plan.PREFIX)}
        self.assertEqual(saved, {"会后总结已经发出", "新会议通知"})

    def test_canonical_notification_opt_in_and_missing_default_ambient(self):
        self.write_canonical({"notification_catchup_enabled": True, "notif_capture_all_local_only": True})
        self.insert("明确订阅后默认开启")
        res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["created"]), ("ok", 1))
        self.configure(ambient_notif_enabled=False)
        with patch.object(source, "read_notifications", side_effect=AssertionError):
            self.assertEqual(catchup.run_catchup(self.hub, now=self.now)["status"], "disabled")

    def test_drafts_media_and_credential_markers_across_scripts(self):
        examples = [
            "[Draft] Test", "【微信红包】 样例", "[Voice Call] 03:12", "[Location] Destination", "[图片] 2",
            "有一条未读消息", "示例OTP是测试", "Your PIN is 1 2 3 4", "临时口令：example", "pwd=TestOnlyPass",
            "token=synthetic_not_a_real_token", "access_token=example", "示例password: тест",
            "2FA: 223541", "passcode是example", "password : example", "成员: 1 2 3 4 5 6",
            "draft: not yet sent", "草稿】成员：等待确认", "口令 835921", "临时密码721843",
            "Your code is 132782", "136821 is your access code", "TOTP 112 730", "api_token=example",
        ]
        for n, text in enumerate(examples):
            self.insert(text, title=f"模拟房间 {n}", offset=n * 50)
        self.insert("二期项目 2026 年度预算", title="模拟控制组")
        self.insert("这是一篇关于Photoshop的文章", title="模拟控制组二")
        res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["created"], res["skipped"]), (2, len(examples)))
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])

    def test_batch_cap_32_deferred_retry_and_no_stale_cursor_skip(self):
        base = self.now - 300_000
        for idx in range(40):
            self.insert(f"批量消息-{idx:02d}", title=f"房间-{idx:02d}", at_ms=base + idx * 1000)

        # Cycle 1: capped at 32 oldest-first; 8 deferred.
        res1 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(res1["status"], "ok")
        self.assertEqual((res1["eligible"], res1["selected"], res1["deferred"], res1["created"]), (40, 32, 8, 32))
        self.assertTrue(res1["receipt_written"])
        self.assertEqual(len(self.receipts()), 1)

        # Cycle 2: NOT fast-pathed because 8 were deferred; catches up remaining 8.
        res2 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(res2["status"], "ok")
        self.assertFalse(res2["fast_path"])
        self.assertEqual((res2["eligible"], res2["selected"], res2["deferred"], res2["created"]), (8, 8, 0, 8))
        self.assertEqual(res2["recorded"], 32)
        self.assertEqual(len(self.receipts()), 2)

        # Cycle 3: settled unchanged eligible set hits fast-path without Hub/L0 scan.
        with (
            patch.object(catchup, "_read_index", side_effect=AssertionError("Hub scan should be bypassed")),
            patch.object(plan.RawLog, "_records", side_effect=AssertionError("L0 scan should be bypassed")),
        ):
            res3 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res3["status"], res3["reason"], res3["fast_path"], res3["created"]), ("unchanged", "unchanged_eligible", True, 0))
        self.assertFalse(res3["receipt_written"])

        # Cycle 4: inserting a NEW notice with an OLDER timestamp (3 days ago) is NOT skipped by any cursor.
        self.insert("较早迟到消息", title="迟到房间", at_ms=self.now - 3 * 86_400_000)
        res4 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res4["status"], res4["fast_path"], res4["created"]), ("ok", False, 1))
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 41)

    def test_fast_path_skips_hub_when_empty_or_only_outside_window_and_invalidates_on_policy_change(self):
        # Empty notifications DB bypasses Hub/L0 scan.
        with (
            patch.object(catchup, "_read_index", side_effect=AssertionError),
            patch.object(plan.RawLog, "_records", side_effect=AssertionError),
        ):
            res_empty = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_empty["status"], res_empty["reason"], res_empty["fast_path"]), ("unchanged", "no_notifications", True))

        # Only too-recent and too-old notifications bypass Hub/L0 scan.
        self.insert("刚到", at_ms=self.now - 10_000)
        self.insert("太久", at_ms=self.now - catchup.MAX_AGE_MS - 10_000)
        with (
            patch.object(catchup, "_read_index", side_effect=AssertionError),
            patch.object(plan.RawLog, "_records", side_effect=AssertionError),
        ):
            res_out = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(
            (res_out["status"], res_out["reason"], res_out["fast_path"], res_out["too_recent"], res_out["too_old"]),
            ("unchanged", "no_eligible_window", True, 1, 1),
        )

        # Excluded in-window notice settles, hits fast-path, then policy change removes exclusion and catches it up.
        self.configure(ambient_exclude_titles=["暂时屏蔽"])
        self.insert("解禁后应补回", title="暂时屏蔽", at_ms=self.now - 120_000)
        res_excl = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_excl["status"], res_excl["excluded"], res_excl["created"]), ("ok", 1, 0))

        with patch.object(catchup, "_read_index", side_effect=AssertionError):
            res_cached = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_cached["status"], res_cached["fast_path"]), ("unchanged", True))

        self.configure(ambient_exclude_titles=[])
        res_unexcl = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_unexcl["status"], res_unexcl["fast_path"], res_unexcl["created"]), ("ok", False, 1))

    def test_nonblocking_flock_returns_busy_without_reading_or_writing(self):
        self.insert("并发锁测试")
        cdir = self.catchup_dir()
        cdir.mkdir(parents=True, exist_ok=True)
        os.chmod(cdir, 0o700)
        lock_file = cdir / ".lock"
        fd = os.open(lock_file, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)

        with patch.object(source, "read_notifications", side_effect=AssertionError):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"], res["created"]), ("busy", "lock_busy", 0))
        self.assertEqual(catchup.exit_code(res), 0)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

        fcntl.flock(fd, fcntl.LOCK_UN)
        res_ok = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_ok["status"], res_ok["created"]), ("ok", 1))

        # Undo also honors writer lock while preview_undo stays read-only.
        receipt = self.receipts()[0]
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        prev = catchup.preview_undo(self.hub, receipt)
        self.assertEqual((prev["status"], prev["reversible"]), ("ok", 1))
        busy_undo = catchup.apply_undo(self.hub, receipt)
        self.assertEqual((busy_undo["status"], busy_undo["reason"]), ("busy", "lock_busy"))
        fcntl.flock(fd, fcntl.LOCK_UN)
        done_undo = catchup.apply_undo(self.hub, receipt)
        self.assertEqual((done_undo["status"], done_undo["reverted"]), ("ok", 1))

    def test_mid_batch_opt_out_and_canonical_deletion_stop_and_preserve_partial_rollback(self):
        self.insert("第一条先写", title="房间甲", offset=0)
        self.insert("第二条被关", title="房间乙", offset=10_000)
        original = HubStore.ingest_event

        def disable_after_first(store, *args, **kwargs):
            saved = original(store, *args, **kwargs)
            self.configure(notification_catchup_enabled=False)
            return saved

        with patch.object(HubStore, "ingest_event", disable_after_first):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual(res["status"], "concurrent_change")
        self.assertEqual(res["reason"], "settings_changed_mid_batch")
        self.assertEqual((res["created"], res["receipt_written"]), (1, True))
        self.assertEqual(catchup.exit_code(res), 1)
        self.assertEqual(len(self.receipts()), 1)

        # Partial write is reversible even while catch-up is disabled.
        receipt = self.receipts()[0]
        self.assertEqual(catchup.preview_undo(self.hub, receipt)["reversible"], 1)
        self.assertEqual(catchup.apply_undo(self.hub, receipt)["reverted"], 1)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

        # Also test deleting canonical config mid-batch when identical legacy file exists.
        self.configure(notification_catchup_enabled=True)
        legacy = self.hub / "inbox/chat/chat_allowlist.json"
        legacy.parent.mkdir(parents=True, exist_ok=True)
        legacy.write_text(self.canonical_config.read_text())
        self.insert("第三条", title="房间丙", offset=20_000)
        self.insert("第四条", title="房间丁", offset=30_000)

        def drop_canonical_after_first(store, *args, **kwargs):
            saved = original(store, *args, **kwargs)
            if self.canonical_config.exists():
                self.canonical_config.unlink()
            return saved

        with patch.object(HubStore, "ingest_event", drop_canonical_after_first):
            res2 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res2["status"], res2["created"], res2["receipt_written"]), ("concurrent_change", 1, True))
        self.assertEqual(restore.undo(self.hub, self.receipts()[-1])["reverted"], 1)

    def test_concurrent_live_delivery_before_first_write_leaves_no_unused_receipt(self):
        self.insert("实时并发到达", title="并发群")
        orig_read = source.read_notifications
        calls = 0

        def inject_live():
            nonlocal calls
            calls += 1
            if calls == 2:
                self.history(
                    name="并发群",
                    text="实时并发到达",
                    kind="notification_message",
                    native="live-just-arrived",
                )
            return orig_read()

        with patch.object(source, "read_notifications", side_effect=inject_live):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["created"], res["receipt_written"]), ("concurrent_change", 0, False))
        self.assertEqual(self.receipts(), [])

        # Retry after concurrent_change is NOT skipped by fast-path and sees live delivery as recorded.
        res2 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res2["status"], res2["fast_path"], res2["recorded"], res2["created"]), ("ok", False, 1, 0))

    def test_mid_batch_pause_preserves_rollback_and_undo_preserves_edited_rows(self):
        self.insert("首条记录", title="项目甲", offset=0)
        self.insert("次条记录", title="项目乙", offset=15_000)
        original = HubStore.ingest_event

        def pause_after_first(store, *args, **kwargs):
            saved = original(store, *args, **kwargs)
            (self.hub / "privacy_pause.json").write_text(
                json.dumps(
                    {
                        "paused_until_ms": self.now + 600_000,
                        "intervals": [[self.when + 100, self.now + 600_000]],
                    }
                )
            )
            return saved

        with patch.object(HubStore, "ingest_event", pause_after_first):
            res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["reason"], res["created"], res["receipt_written"]), ("concurrent_change", "paused_mid_batch", 1, True))
        receipt = self.receipts()[0]
        # Compatible with existing restore_notifications.py undo even while paused.
        self.assertEqual(restore.undo(self.hub, receipt, preview_only=True), {"reversible": 1, "preserved": 0})
        self.assertEqual(restore.undo(self.hub, receipt), {"reverted": 1, "preserved": 0})

        # Unpause while keeping historical pause interval covering 次条记录;
        # insert two new notices outside the pause interval and verify undo preserves edited row.
        (self.hub / "privacy_pause.json").write_text(
            json.dumps(
                {
                    "paused_until_ms": 0,
                    "intervals": [[self.when + 100, self.when + 20_000]],
                }
            )
        )
        self.insert("保留编辑行", title="项目丙", offset=30_000)
        self.insert("可回退行", title="项目丁", offset=40_000)
        res2 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res2["status"], res2["excluded"], res2["created"]), ("ok", 1, 2))
        rows = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual(len(rows), 2)
        edited_id = rows[0]["id"]
        self.store.update_raw_privacy(edited_id, "shareable")
        receipt2 = self.receipts()[-1]
        self.assertEqual(catchup.preview_undo(self.hub, receipt2)["reversible"], 1)
        self.assertEqual(catchup.preview_undo(self.hub, receipt2)["preserved"], 1)
        undone = catchup.apply_undo(self.hub, receipt2)
        self.assertEqual((undone["status"], undone["reverted"], undone["preserved"]), ("ok", 1, 1))
        self.assertEqual([r["id"] for r in self.store.list_raw(agent=False, sources=["wechat"])], [edited_id])

    def test_private_permissions_no_pii_or_tokens_and_unsafe_dir_or_state_rejected(self):
        secret_title = "极密联系人群"
        secret_body = "极密正文不可泄漏"
        self.insert(secret_body, title=secret_title)
        self.insert("验证码 678123", title="安全通道", offset=1000)

        buf = io.StringIO()
        with redirect_stdout(buf):
            code = catchup.main(["--data-dir", str(self.hub)])
        self.assertEqual(code, 0)
        raw_out = buf.getvalue()
        self.assertEqual(len(raw_out.strip().splitlines()), 1)
        parsed = json.loads(raw_out)
        self.assert_contract(parsed)
        self.assertEqual((parsed["status"], parsed["created"], parsed["protected"]), ("ok", 1, 1))

        # Check permissions on catchup dir, receipt, lock, and state.json.
        cdir = self.catchup_dir()
        self.assertEqual(cdir.stat().st_mode & 0o777, 0o700)
        receipt = self.receipts()[0]
        state_file = cdir / "state.json"
        lock_file = cdir / ".lock"
        for path in (receipt, state_file, lock_file):
            st = path.lstat()
            self.assertEqual(st.st_mode & 0o077, 0)
            self.assertEqual(st.st_nlink, 1)

        receipt_text = receipt.read_text()
        state_text = state_file.read_text()
        undo_token = json.loads(receipt_text)["undo"]
        for sensitive in (secret_title, secret_body, "678123", undo_token, str(self.hub), str(receipt)):
            self.assertNotIn(sensitive, raw_out)
        for sensitive in (secret_title, secret_body, "678123", undo_token):
            self.assertNotIn(sensitive, state_text)
        for sensitive in (secret_title, secret_body, "678123"):
            self.assertNotIn(sensitive, receipt_text)

        # World-readable state.json rejected.
        os.chmod(state_file, 0o644)
        res_bad_state = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_bad_state["status"], res_bad_state["reason"]), ("error", "state_file_unsafe"))
        self.assertEqual(catchup.exit_code(res_bad_state), 1)
        os.chmod(state_file, 0o600)

        # Group/world-accessible catchup dir rejected.
        os.chmod(cdir, 0o755)
        res_bad_dir = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_bad_dir["status"], res_bad_dir["reason"]), ("error", "receipt_dir_unsafe"))
        self.assertEqual(catchup.exit_code(res_bad_dir), 1)
        os.chmod(cdir, 0o700)

        # Symlinked or world-readable receipt rejected on undo.
        bad_receipt = self.root / "bad_receipt.json"
        bad_receipt.write_text(receipt_text)
        os.chmod(bad_receipt, 0o644)
        res_bad_rec = catchup.preview_undo(self.hub, bad_receipt)
        self.assertEqual((res_bad_rec["status"], res_bad_rec["reason"]), ("invalid_receipt", "invalid_receipt"))
        self.assertEqual(catchup.exit_code(res_bad_rec), 1)

        link_receipt = self.root / "link_receipt.json"
        link_receipt.symlink_to(receipt)
        res_link_rec = catchup.apply_undo(self.hub, link_receipt)
        self.assertEqual((res_link_rec["status"], res_link_rec["reason"]), ("invalid_receipt", "invalid_receipt"))

        # Cold rebuild keeps agent isolation intact.
        self.store.rebuild_from_l0()
        rows = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual(len(rows), 1)
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
        with self.assertRaises(HubStoreError):
            self.store.get_raw(rows[0]["id"], agent=True)

    def test_typed_failures_missing_access_missing_db_unstable_schema_and_unsafe_paths(self):
        self.insert("权限测试")

        # Missing read access on synthetic notification DB (chmod 000).
        os.chmod(self.db, 0o000)
        try:
            res_perm = catchup.run_catchup(self.hub, now=self.now)
        finally:
            os.chmod(self.db, 0o600)
        self.assertEqual((res_perm["status"], res_perm["reason"]), ("access_denied", "notification_access_denied"))
        self.assertEqual(catchup.exit_code(res_perm), 1)

        # Simulated TCC PermissionError from lstat/open.
        with patch.object(source, "read_notifications", side_effect=PermissionError(1, "Operation not permitted")):
            res_tcc = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_tcc["status"], res_tcc["reason"]), ("access_denied", "notification_access_denied"))

        # Missing notification DB.
        missing_db = self.root / "no-such-db"
        with patch.object(source, "NOTIFICATIONS", missing_db):
            res_missing = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_missing["status"], res_missing["reason"]), ("source_missing", "notification_db_missing"))
        self.assertEqual(catchup.exit_code(res_missing), 1)

        # Unstable DB (orphan -journal).
        journal = Path(str(self.db) + "-journal")
        journal.write_bytes(b"")
        res_unstable = catchup.run_catchup(self.hub, now=self.now)
        journal.unlink()
        self.assertEqual((res_unstable["status"], res_unstable["reason"]), ("source_unavailable", "notification_db_unstable"))

        # Unexpected schema in notification DB.
        bad_schema_db = self.root / "bad_schema"
        with closing(sqlite3.connect(bad_schema_db)) as db:
            db.execute("CREATE TABLE unrelated(x INTEGER)")
        with patch.object(source, "NOTIFICATIONS", bad_schema_db):
            res_schema = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_schema["status"], res_schema["reason"]), ("source_unavailable", "notification_db_schema"))

        # Symlinked notification DB rejected.
        sym_db = self.root / "sym_db"
        sym_db.symlink_to(self.db)
        with patch.object(source, "NOTIFICATIONS", sym_db):
            res_sym = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_sym["status"], res_sym["reason"]), ("source_unavailable", "notification_db_unsafe"))

        # Symlinked --data-dir rejected.
        sym_hub = self.root / "sym_hub"
        sym_hub.symlink_to(self.hub)
        res_hub = catchup.run_catchup(sym_hub, now=self.now)
        self.assertEqual((res_hub["status"], res_hub["reason"]), ("hub_unavailable", "hub_unsafe"))
        self.assertEqual(catchup.exit_code(res_hub), 1)

        # Missing --data-dir rejected.
        res_no_hub = catchup.run_catchup(self.root / "nonexistent-hub", now=self.now)
        self.assertEqual((res_no_hub["status"], res_no_hub["reason"]), ("hub_unavailable", "hub_missing"))

        # Malformed / duplicate-key canonical config and malformed / missing plugins_state.
        old_cfg = self.canonical_config.read_text()
        self.canonical_config.write_text(
            '{"ambient_notif_enabled":true,"notif_capture_all_local_only":true,'
            '"notification_catchup_enabled":true,"notification_catchup_enabled":false}'
        )
        res_dup_key = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_dup_key["status"], res_dup_key["reason"]), ("config_invalid", "config_invalid"))
        self.canonical_config.write_text(old_cfg)

        old_plugins = self.plugins.read_text()
        self.plugins.write_text('{"enabled": "not-a-dict"}')
        res_bad_plugins = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_bad_plugins["status"], res_bad_plugins["reason"]), ("config_invalid", "config_invalid"))
        self.plugins.unlink()
        res_missing_plugins = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res_missing_plugins["status"], res_missing_plugins["reason"]), ("disabled", "plugin_disabled"))
        self.plugins.write_text(old_plugins)

    def test_corrupt_state_falls_back_ambiguous_never_caches_and_hub_replacement_invalidates(self):
        # 1. Ambiguous session conflict does not cache fast-path.
        self.insert("歧义测试消息", title="同名会话")
        self.history(sid="imported-other", name="同名会话", at_ms=self.now - 90_000_000, native="imp-1")
        res1 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res1["status"], res1["ambiguous"], res1["created"]), ("ok", 1, 0))
        self.assertFalse((self.catchup_dir() / "state.json").exists())
        res2 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res2["status"], res2["fast_path"], res2["ambiguous"]), ("ok", False, 1))

        # 2. Normal notice settles, corrupt state.json falls back cleanly to full scan, then re-settles.
        self.insert("独立消息", title="独立房间")
        res3 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res3["status"], res3["created"]), ("ok", 1))
        # Resolve ambiguity by excluding 同名会话 so state.json gets written.
        self.configure(ambient_exclude_titles=["同名会话"])
        res4 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res4["status"], res4["ambiguous"], res4["excluded"]), ("ok", 0, 1))
        state_file = self.catchup_dir() / "state.json"
        self.assertTrue(state_file.exists())

        state_file.write_text("{corrupt-json")
        res5 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res5["status"], res5["fast_path"], res5["recorded"]), ("ok", False, 1))
        with patch.object(catchup, "_read_index", side_effect=AssertionError):
            res6 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res6["status"], res6["fast_path"]), ("unchanged", True))

        # 3. Replacing Hub DB with a fresh database invalidates fast-path.
        self.store.close()
        for suffix in ("", "-wal", "-shm"):
            p = Path(str(self.hub / "hub.sqlite3") + suffix)
            if p.exists():
                p.unlink()
        raw_dir = self.hub / "raw"
        if raw_dir.exists():
            for child in sorted(raw_dir.rglob("*"), reverse=True):
                if child.is_file():
                    child.unlink()
                elif child.is_dir():
                    child.rmdir()
        self.store = HubStore(self.hub)
        res7 = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res7["status"], res7["fast_path"], res7["created"]), ("ok", False, 1))

    def test_cross_channel_ocr_tombstone_middle_dot_and_secret_protections_preserved(self):
        self.configure(ambient_exclude_titles=["机密·组"])
        # Excluded via middle-dot confusable.
        self.insert("不可收录", title="机密•组")
        # Already captured via live OCR visible_message.
        self.history(name="实时房间", text="屏幕已采集", kind="visible_message", native="ocr-1")
        self.insert("屏幕已采集", title="实时房间", offset=200)
        # Deleted/tombstoned OCR record surviving cold rebuild.
        tomb_id = self.history(name="删除房间", text="已被用户删掉", kind="visible_message", native="ocr-del")
        self.store.delete_raw(tomb_id)
        self.store.rebuild_from_l0()
        self.insert("已被用户删掉", title="删除房间")
        # Masked, draft, system, and credential banners.
        self.insert("[图片]", title="普通房间")
        self.insert("[草稿]未发", title="普通房间", offset=100)
        self.insert("系统通知", title="微信团队", offset=200)
        self.insert("一次性密码 998877", title="普通房间", offset=300)
        # One valid ordinary message.
        self.insert("合法补采消息", title="正常组 (5)", offset=400)

        res = catchup.run_catchup(self.hub, now=self.now)
        self.assert_contract(res)
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["excluded"], 1)
        self.assertEqual(res["recorded"], 1)
        self.assertEqual(res["withdrawn"], 1)
        self.assertEqual(res["placeholder"], 2)
        self.assertEqual(res["system"], 1)
        self.assertEqual(res["protected"], 1)
        self.assertEqual(res["created"], 1)
        rows = [
            r for r in self.store.list_raw(agent=False, sources=["wechat"]) if r["kind"] == "notification_message"
        ]
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["content"]["text"], "合法补采消息")
        self.assertTrue(rows[0]["context"]["is_group"])
        self.assertEqual(rows[0]["privacy"]["tier"], "local_only")
        self.assertTrue(rows[0]["privacy"]["device_bound"] and rows[0]["privacy"]["locked"])

    def test_cli_subprocess_isolated_hub_python_contract_and_undo(self):
        script = Path(__file__).resolve().parent / "notification_catchup.py"
        restore_script = Path(__file__).resolve().parent / "restore_notifications.py"

        # 1. Missing mandatory --data-dir exits 2.
        proc_missing = subprocess.run(
            [sys.executable, "-IB", str(script)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_missing.returncode, 2)

        # 2. Disabled catch-up via real subprocess -IB returns exact JSON contract, empty stderr, exit 0,
        # without ever touching real OS notifications.
        self.configure(notification_catchup_enabled=False)
        proc_disabled = subprocess.run(
            [sys.executable, "-IB", str(script), "--data-dir", str(self.hub)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_disabled.returncode, 0)
        self.assertEqual(proc_disabled.stderr, "")
        parsed = json.loads(proc_disabled.stdout)
        self.assert_contract(parsed)
        self.assertEqual((parsed["status"], parsed["reason"]), ("disabled", "catchup_disabled"))

        # 3. Create synthetic record in-process, then verify --preview-undo and --undo via real -IB subprocess
        # and confirm compatibility with restore_notifications.py --preview-undo.
        self.configure(notification_catchup_enabled=True)
        self.insert("子进程回退测试", title="子进程房间")
        res = catchup.run_catchup(self.hub, now=self.now)
        self.assertEqual((res["status"], res["created"]), ("ok", 1))
        receipt = self.receipts()[0]

        proc_owner_preview = subprocess.run(
            [sys.executable, "-IB", str(restore_script), "--root", str(self.hub), "--preview-undo", str(receipt)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_owner_preview.returncode, 0)
        self.assertEqual(json.loads(proc_owner_preview.stdout), {"preserved": 0, "reversible": 1})

        proc_preview = subprocess.run(
            [sys.executable, "-IB", str(script), "--data-dir", str(self.hub), "--preview-undo", str(receipt)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_preview.returncode, 0)
        self.assertEqual(proc_preview.stderr, "")
        self.assertEqual(
            json.loads(proc_preview.stdout),
            {
                "mode": "preview_undo",
                "preserved": 0,
                "reason": "ok",
                "reversible": 1,
                "schema_version": 1,
                "status": "ok",
            },
        )
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)

        proc_undo = subprocess.run(
            [sys.executable, "-IB", str(script), "--data-dir", str(self.hub), "--undo", str(receipt)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(proc_undo.returncode, 0)
        self.assertEqual(proc_undo.stderr, "")
        self.assertEqual(
            json.loads(proc_undo.stdout),
            {
                "mode": "undo",
                "preserved": 0,
                "reason": "ok",
                "reverted": 1,
                "schema_version": 1,
                "status": "ok",
            },
        )
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])


if __name__ == "__main__":
    unittest.main()
