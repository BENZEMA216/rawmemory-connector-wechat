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
    def test_check_draft_before_splitting_at_a_colon(self):
        for note in ("草稿：尚未发送正文", "draft: unsent note", "草稿] 成员：草稿内容",
                     "草稿】成员：未发送", "[2条] 草稿: 新的未发消息", "DRAFT] person: unsent",
                     "成员: 草稿：尚未发送", "草\u200b稿：仅供编辑"):
            self.assertEqual(self.send(row(body=note))["created"], 0, note)
        self.assertEqual(self.query(), [])
        self.assertEqual(self.send(row(body="小李：草稿已经修改完了"))["created"], 1)

    def test_summary_ellipsis_variants_need_complete_body_evidence(self):
        tails = ["...", "…", "⋯", "···", "•••", ". . ."]
        stem = "成员：会议材料准备齐全"
        self.assertEqual(self.send(row(body=stem + tails[0]))["created"], 1)
        for tail in tails:
            self.assertEqual(self.send(row(body=stem + tail))["created"], 0)
        self.message(content={"text": "会议材料准备齐全后请补···"})
        self.assertEqual(side.coverage(self.root)["matched"], 0)
        self.message(kind="message", content={"text": "会议材料准备齐全后请补上附件"})
        self.assertEqual(side.coverage(self.root)["matched"], 1)
        for tail in tails:
            self.assertEqual(self.send(row(body="成员：会议材料准备齐全后请" + tail))["created"], 0)

    def test_colon_in_direct_message_is_not_proof_of_sender(self):
        self.assertEqual(self.send(row(body="会议议程：需要考虑到场的人数…"))["created"], 1)
        self.message(kind="message", actor="测试成员", content={"text": "会议议程：需要考虑到场的人数和位置"})
        self.assertEqual(side.coverage(self.root)["matched"], 1)

    def test_group_sender_conflicts_and_plain_outgoing_echoes(self):
        group = {"session_id": source.sid("样例社团"), "session_name": "样例社团", "is_group": True}
        self.message(kind="message", actor="甲方", content={"text": "知道了"}, context=group)
        self.message(kind="visible_message", actor="self", content={"text": "明天见"},
                     context={**group, "bubble_side": "self"})
        self.assertEqual(self.send(row(body="甲方：知道了"))["created"], 0)
        self.assertEqual(self.send(row(body="明天见"))["created"], 0)
        for phrase in ("乙方：知道了", "乙方：明天见"):
            self.assertEqual(self.send(row(body=phrase))["created"], 1)
        self.assertEqual(side.coverage(self.root)["matched"], 0)
        self.message(actor="乙方", content={"text": "明天见"}, context=group)
        self.assertEqual(side.coverage(self.root)["matched"], 1)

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
        with self.assertRaisesRegex(ValueError, "Expired"):
            self.send(row(), observed=now_ms() - 90000)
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

    def test_visible_weekday_and_month_labels_use_local_calendar(self):
        # Saturday after New Year. A yearless December date lies in the previous year.
        dt0 = dt.datetime(2027, 1, 2, 23, 55, 10)
        stamp = int(dt0.timestamp() * 1000)
        for expected, labels in [
            ("2026-12-31 00:00", ("星期四", "周四", "Thu", "Thursday", "12/31", "26.12.31", "12月31日",
                                  "2026年12月31号", "Dec 31", "December 31, 2026")),
            ("2027-01-01 00:00", ("昨日", "昨天", "Yesterday", "Jan. 1", "1-1", "周五")),
            ("2027-01-02 00:00", ("凌晨12:00", "12:00 AM")),
            ("2027-01-02 11:20", ("早上11:20", "上午11:20")),
            ("2027-01-02 12:30", ("中午12:30", "12:30PM")),
            ("2027-01-02 13:30", ("下午1:30", "中午1:30", "1:30 pm")),
            ("2027-01-02 21:05", ("晚上 9：05", "9:05PM")),
        ]:
            for label in labels:
                with self.subTest(label=label):
                    a, b = side.interval(label, stamp)
                    self.assertEqual(dt.datetime.fromtimestamp(a / 1000).strftime("%Y-%m-%d %H:%M"), expected)
                    self.assertEqual(b - a, (60 if ":" in label or "：" in label else 86400) * 1000)
        for label in ("刚刚", "Just now"):
            a, b = side.interval(label, stamp)
            self.assertLessEqual(a, stamp - 60_000)
            self.assertLessEqual(b, stamp + 1)
            self.assertGreater(b, stamp)
        for label in ("2027/1/3", "2026年13月32日", "22:60", "14:30 pm", "下午2:30 AM",
                      "11:23 rubbish", "2027/01/02 23:56", "Saturday", "nil"):
            with self.assertRaises(ValueError, msg=label):
                side.interval(label, stamp)

    def test_coarse_label_permissions_and_rescan(self):
        previous = dt.datetime.now().date() - dt.timedelta(days=3)
        day = previous.strftime("%Y/%m/%d")
        weekday = "周" + "一二三四五六日"[previous.weekday()]
        x = {**row(), "timeLabel": weekday}
        t = int(dt.datetime.combine(previous, dt.time(12, 46)).timestamp() * 1000)
        scope = {"windows": [(t, t + 1)], "bindings": {}, "names": {}, "excluded": []}
        self.assertIsNone(side._parse(x, now_ms(), scope))
        self.assertEqual(self.send(x)["created"], 1)
        self.assertEqual(self.send({**x, "timeLabel": day})["created"], 0)
        self.assertEqual(len(self.query()), 1)


    def test_late_disable_rolls_back_preview_in_index_and_replay(self):
        first = side._settings
        reads = 0

        def switch(root):
            nonlocal reads
            current = first(root)
            reads += 1
            if reads == 2:
                self.configure(sidebar_previews_enabled=False)
            return current

        with patch.object(side, "_settings", side_effect=switch), self.assertRaises(ValueError):
            self.send(row(), row("第二样例群"))
        self.assertEqual(self.query(), [])
        self.assertFalse(any((self.root / "raw").rglob("wechat.jsonl")))
        self.store.close()
        (self.root / "hub.sqlite3").unlink()
        self.store = HubStore(self.root)
        self.addCleanup(self.store.close)
        self.store.rebuild_from_l0()
        self.assertEqual(self.query(), [])

    def test_cover_only_complete_body_and_never_another_fragment(self):
        sample = {**row(body="成员：会议材料准备齐全…"), "truncated": True}
        self.assertEqual(self.send(sample)["created"], 1)
        session = {"session_id": source.sid("样例社团"), "session_name": "样例社团"}
        self.message(content={"text": "会议材料准备齐全了请耐心…"})
        self.message(kind="visible_message", context={**session, "truncated": True})
        self.assertEqual(side.coverage(self.root)["preview_only"], 1)
        self.message(kind="message")
        self.assertEqual(side.coverage(self.root)["matched"], 1)

    def test_private_inputs_not_reclassified_by_sender_prefix(self):
        for text in ("[语音通话] 通话时长 02:05", "[视频通话] 未接通", "[微信红包] 测试",
                     "[Location] Example", "[Transfer] money", "[Contact Card] Example",
                     "[Red Packet] test", "[Mini Program] test", "[合并转发] 新消息",
                     "token=synthetic_example_value", "api_key: ExampleSyntheticOnlyNotReal",
                     "登录passcode是x", "我的password:dummy", "示例OTP是短码", "[Draft] unfinished",
                     "「草稿」尚未发送", "(草稿) 不应记录", "草稿] 还有缺口", "draft: do not post"):
            self.assertEqual(self.send(row(body="成员：" + text))["created"], 0, text)

    def test_chatroom_identifier_and_legacy_restriction(self):
        title = "样例社团"
        keys = {source.sid(title): "1001@chatroom"}
        self.configure(session_aliases=keys)
        self.assertEqual(self.send(row())["created"], 1)
        self.assertEqual(self.query()[0]["context"]["session_id"], "1001@chatroom")
        older = self.root / "inbox/chat/chat_allowlist.json"
        older.parent.mkdir(exist_ok=True, parents=True)
        for extra in ({"exclude_sessions": ["1001@chatroom"]},
                      {"session_tiers": {"1001@chatroom": "redacted"}},
                      {"session_aliases": {source.sid(title): "1002@chatroom"}}):
            older.write_text(json.dumps({"session_aliases": keys, **extra}))
            self.assertEqual(self.send(row(body="会议时间更新"))["created"], 0)
        self.configure()
        older.write_text(json.dumps({"session_aliases": keys, "exclude_sessions": ["1001@chatroom"]}))
        self.assertEqual(self.send(row(body="会议地点更新"))["created"], 0)

    def test_orphan_structured_recall_prevents_capture(self):
        self.message(kind="message_recall", actor="system", content={"text": "[Message withdrawn]"},
                     context={"session_id": source.sid("样例社团"), "session_name": "样例社团",
                              "recalled": True, "recalled_source_id": "example"})
        self.assertEqual(self.send(row())["created"], 0)

    def test_preview_undo_ignores_rows_observed_after_owner_review(self):
        self.assertEqual(self.send(row())["created"], 1)
        selected = frozenset(x["id"] for x in self.query())
        self.assertEqual(side.undo(self.root, selected_ids=selected)["reversible"], 1)
        self.assertEqual(self.send(row("后来观察到的样例"))["created"], 1)
        self.assertEqual(side.undo(self.root, preview_only=False, selected_ids=selected)["reverted"], 1)
        remaining, = self.query()
        self.assertNotIn(remaining["id"], selected)
        self.assertEqual(remaining["context"]["session_name"], "后来观察到的样例")
