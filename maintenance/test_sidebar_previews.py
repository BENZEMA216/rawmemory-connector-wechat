"""Only synthetic sidebar text in an isolated personal Hub."""
from __future__ import annotations

import datetime as dt
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import notification_source as source
import sidebar_previews as side
from context_hub.models import now_ms
from context_hub.personal_mode import set_mode
from context_hub.store import HubStore


def row(title="样例社团", body="会议材料准备齐全了", **kwargs):
    return dict(title=title, summary=body, timeLabel="12:32", truncated=False, **kwargs)


class SidebarTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.store = HubStore(self.root)
        self.addCleanup(self.store.close)
        self.flags = {
            "sidebar_previews_enabled": True,
            "ambient_ocr_enabled": True,
            "ocr_capture_all_local_only": True,
            "ambient_notif_enabled": False,
            "allow_sessions": ["样例社团"],
            "default_allowed_tier": "shareable",
        }
        self.path = self.root / "plugin_configs" / (source.PLUGIN + ".json")
        self.path.parent.mkdir(exist_ok=True)
        self.configure()
        (self.root / "plugins").mkdir(exist_ok=True)
        (self.root / "plugins/plugins_state.json").write_text(json.dumps({
            "enabled": {source.PLUGIN: True}, "privacy_overrides": {source.PLUGIN: "shareable"}
        }))
        set_mode(self.root, True)
        self.time = now_ms() - 620_000
        self.label = dt.datetime.fromtimestamp(self.time / 1000).strftime("%Y/%m/%d %H:%M")
        code = patch.object(side.restore, "_device", return_value="test-mac")
        code.start()
        self.addCleanup(code.stop)

    def configure(self, **updates):
        self.path.write_text(json.dumps(self.flags | updates), encoding="utf-8")

    def send(self, *inputs, **kwargs):
        rows = [{**x, "timeLabel": self.label if x["timeLabel"] == "12:32" else x["timeLabel"]} for x in inputs]
        return side.accept(self.root, {"observed": now_ms(), "rows": rows} | kwargs)

    def query(self):
        with self.store._tx(False) as db:
            return [json.loads(x[0]) for x in db.execute(
                "SELECT event_json FROM raw_events WHERE source='wechat' AND deleted=0 ORDER BY t_start"
            )]

    def message(self, kind="notification_message", sid=None, **changes):
        data = {
            "source": "wechat", "kind": kind, "t_start": self.time, "actor": "成员",
            "context": {"session_id": sid or source.sid("样例社团"), "session_name": "样例社团"},
            "content": {"text": "会议材料准备齐全了"},
            "privacy": {"tier": "local_only"},
            "provenance": {"connector": "test-visible", "source_id": "sample-" + kind},
        }
        return self.store.ingest_event(data | changes)["event"]["id"]

    def test_visible_preview_is_not_a_message_or_a_claim_about_the_sender(self):
        sample = {**row(body="成员：会议材料准备…", unread=3), "truncated": True}
        self.assertEqual(self.send(sample)["created"], 1)
        self.assertEqual(self.send({**sample, "unread": 4})["created"], 0)
        item, = self.query()
        self.assertEqual(item["kind"], "sidebar_preview")
        self.assertEqual(item["actor"], "unknown")
        self.assertEqual(item["context"]["evidence_type"], "sidebar_preview")
        self.assertIs(item["context"]["truncated"], True)
        self.assertEqual(item["context"]["unread"], 3)
        self.assertEqual(item["context"]["time_basis"], "observation")
        self.assertGreater(item["t_start"], self.time)
        self.assertEqual(item["privacy"]["tier"], "local_only")
        self.assertTrue(item["privacy"]["locked"])
        self.assertTrue(item["privacy"]["device_bound"])
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
        self.assertEqual(side.coverage(self.root)["matched"], 0)
        self.message("visible_message")
        self.assertEqual(side.coverage(self.root)["matched"], 1)
        self.assertEqual(len(self.query()), 2)
        self.assertEqual(self.query()[-1], item)

    def test_do_not_duplicate_live_or_removed_bodies(self):
        rid = self.message()
        for body in ("会议材料准备齐全了", "成员：会议材料准备齐全了", "成员：会议材料准备…"):
            self.assertEqual(self.send(row(body=body))["created"], 0)
        self.store.delete_raw(rid)
        self.assertEqual(self.send(row())["created"], 0)
        self.assertEqual(self.query(), [])

    def test_suppress_recall_ambiguity_and_deny_only_names(self):
        self.message(sid="wx_other")
        self.assertEqual(self.send(row(body="不同的摘要内容"))["created"], 0)
        self.configure(ambient_exclude_titles=["示例·房间"])
        self.assertEqual(self.send(row("示例房间"))["created"], 0)
        self.assertEqual(self.send(row("示例房间二"), row("示例房间二", body="其他文本"))["created"], 0)

    def test_numeric_suffix_in_a_room_is_not_a_code_in_message_text(self):
        self.assertEqual(self.send(row("项目样例 2042", body="稍后确认议题…", unread=1))["created"], 1)
        for text in ("4321", "临时口令 013842", "登录码：9 3 7 4", "Your code is 130498", "7 8 9 0"):
            self.assertEqual(self.send(row("项目样例 2042", body=text))["created"], 0)
        self.assertEqual(self.send(row("验证码 2042"))["created"], 0)
        self.assertEqual(len(self.query()), 1)

    def test_no_drafts_credentials_media_untrusted_or_clipped_headers(self):
        for body in ["[草稿]晚点发送", "[Draft] pending", "验证码 437052", "请使用 OTP 441933", "381725",
                     "成员：[语音]", "成员：[图片]", "成员：[链接] example", "撤回了一条消息", "https://a.invalid/?token=1",
                     "密码：测试", " ", "ab\ncd", 8, None]:
            self.assertEqual(self.send(row(body=body))["created"], 0, body)
        for title in ["测试组…", "测试...", "公众号", "服务号", "微信", "搜索", "[草稿]流程", ""]:
            self.assertEqual(self.send(row(title))["created"], 0, title)
        for invalid in ({"timeLabel": "00:77"}, {"timeLabel": ""}, {"unread": True}, {"truncated": 1}):
            self.assertEqual(self.send(row() | invalid)["created"], 0, invalid)

    def test_pause_spans_and_policy(self):
        for key in ("sidebar_previews_enabled", "ambient_ocr_enabled", "ocr_capture_all_local_only"):
            self.configure(**{key: False})
            with self.assertRaises(ValueError):
                self.send(row())
        self.configure()
        self.assertEqual(self.send(row(), observed=now_ms() - 90000)["created"], 0)
        p = self.root / "privacy_pause_history.json"
        p.write_text(json.dumps({"paused_until_ms": 0, "intervals": [[self.time, self.time + 1]]}))
        (self.root / "privacy_pause.json").write_text(json.dumps(
            {"paused_until_ms": 0, "intervals": [], "archived_intervals": True}))
        self.assertEqual(self.send(row())["created"], 0)
        set_mode(self.root, False)
        with self.assertRaises(ValueError):
            self.send(row())
        self.assertEqual(self.query(), [])

    def test_no_changes_after_disable_between_read_and_write(self):
        original = side._settings
        def revoke(root):
            value = original(root)
            self.configure(sidebar_previews_enabled=False)
            return value
        with patch.object(side, "_settings", side_effect=revoke), self.assertRaises(ValueError):
            self.send(row())
        self.assertEqual(self.query(), [])

    def test_withdrawal_and_receipt_do_not_touch_ordinary_events(self):
        self.assertEqual(self.send(row(), row("另一个房间"))["created"], 2)
        self.message()
        self.assertEqual(side.undo(self.root, preview_only=True)["reversible"], 2)
        self.assertEqual(side.undo(self.root, preview_only=False)["reverted"], 2)
        self.assertEqual(side.undo(self.root, preview_only=False)["reverted"], 0)
        self.assertEqual(self.send(row("另一个房间"))["created"], 0)
        active, = self.query()
        self.assertEqual(active["kind"], "notification_message")
