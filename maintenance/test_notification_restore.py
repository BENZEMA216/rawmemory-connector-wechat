"""Offline tests. Needs the Raw Memory runtime, never the user's notification centre."""

import json
import os
import plistlib
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

import notification_source as source
import restore_notifications as restore
from context_hub.models import now_ms
from context_hub.personal_mode import set_mode
from context_hub.store import HubStore, HubStoreError


class RecoveryTests(unittest.TestCase):
    def test_native_removal_after_first_insertion_stops_batch(self):
        self.insert("第一条")
        self.insert("即将被系统移除", offset=29800)
        original = HubStore.ingest_event

        def clear(store, *args, **kwargs):
            saved = original(store, *args, **kwargs)
            with closing(sqlite3.connect(self.db)) as db:
                db.execute("DELETE FROM record")
                db.commit()
            return saved

        with patch.object(HubStore, "ingest_event", clear), self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)

    def test_owner_deletion_after_first_insertion_stops_batch(self):
        self.insert("第一条")
        self.insert("即将被删除", offset=30000)
        original = HubStore.ingest_event

        def withdraw(store, *args, **kwargs):
            added = original(store, *args, **kwargs)
            if args[0]["t_start"] != self.when:
                return added
            native = original(
                store,
                {
                    "source": "wechat",
                    "kind": "visible_message",
                    "t_start": self.when + 30000,
                    "context": {"session_id": source.sid("实验房间"), "session_name": "实验房间"},
                    "content": {"text": "即将被删除"},
                    "privacy": {"tier": "local_only"},
                    "provenance": {"connector": "test-visible", "source_id": "test-deleted"},
                },
            )
            store.delete_raw(native["event"]["id"])
            return added

        with patch.object(HubStore, "ingest_event", withdraw), self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)
        self.assertEqual(self.preview()["eligible"], 0)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.hub = self.root / "hub"
        self.db = self.root / "db"
        self.store = HubStore(self.hub)
        self.addCleanup(self.store.close)
        set_mode(self.hub, True)
        self.config = self.hub / "inbox/chat/chat_allowlist.json"
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(
            json.dumps({"ambient_notif_enabled": True, "notif_capture_all_local_only": True})
        )
        self.plugins = self.hub / "plugins/plugins_state.json"
        self.plugins.parent.mkdir(exist_ok=True)
        self.plugins.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "privacy_overrides": {source.PLUGIN: "shareable"}})
        )
        with closing(sqlite3.connect(self.db)) as db:
            db.executescript("""
                CREATE TABLE app(app_id INTEGER,identifier TEXT);
                INSERT INTO app VALUES(1,'com.tencent.xinWeChat'),(2,'example.other');
                CREATE TABLE record(app_id INTEGER,data BLOB,delivered_date REAL);
            """)
        self.when = now_ms() - 600000
        self.i = 0
        self.mock_source = patch.object(source, "NOTIFICATIONS", self.db)
        self.mock_source.start()
        self.addCleanup(self.mock_source.stop)
        self.receipt = self.root / "undo.json"

    def insert(self, text="核对盒子数量", title="实验房间", *, app=1, offset=0, native=None, **extra):
        self.i += 1
        req = {"titl": title, "body": text, "iden": native or f"case-{self.i}", **extra}
        payload = plistlib.dumps({"req": req}, fmt=plistlib.FMT_BINARY)
        with closing(sqlite3.connect(self.db)) as db:
            db.execute(
                "INSERT INTO record VALUES(?,?,?)", (app, payload, (self.when + offset) / 1000 - 978307200)
            )
            db.commit()

    def preview(self):
        return restore.preview(self.hub)

    def apply(self):
        return restore.apply(self.hub, self.preview()["plan"], self.receipt)

    def configure(self, **values):
        self.config.write_text(json.dumps({**json.loads(self.config.read_text()), **values}))

    def history(
        self,
        *,
        sid=None,
        name="实验房间",
        group=False,
        actor="peer",
        text="核对盒子数量",
        offset=0,
        kind="message",
        native="fixture",
        store=None,
    ):
        return (store or self.store).ingest_event(
            {
                "source": "wechat",
                "kind": kind,
                "actor": actor,
                "t_start": self.when + offset,
                "context": {"session_id": sid or source.sid(name), "session_name": name, "is_group": group},
                "content": {"text": text},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-notification", "source_id": native},
            }
        )["event"]["id"]

    def test_mixed_display_alias_and_intermediate_exclusion(self):
        self.configure(
            session_aliases={"工坊Lab": "skip-id", "skip-id": "other-id"}, exclude_sessions=["skip-id"]
        )
        self.insert(title="工坊 Lab")
        self.assertEqual(self.preview().get("excluded"), 1)

    def test_changed_title_with_two_alias_hops_keeps_withdrawal(self):
        old = source.sid("实验房间")
        self.configure(session_aliases={old: "middle", "middle": "current"})
        self.insert()
        self.store.delete_raw(self.history(sid=old, name="从前的名字", kind="visible_message"))
        self.store.rebuild_from_l0()
        self.assertEqual(self.preview().get("withdrawn"), 1)

    def test_recall_is_evidence_even_when_not_an_importable_record(self):
        self.insert("第一问")
        self.insert("撤回了一条消息", subt="成员甲")
        self.insert("第二问", title="试验台")
        self.insert("撤回了一条消息", title="试验台", native="reuse")
        self.insert("撤回了一条消息", title="试验台", native="reuse")
        self.insert("第三问", title="独立组")
        self.assertEqual(self.preview()["eligible"], 1)

    def test_code_banner_hash_survives_missing_body(self):
        import notification_plan as plan

        text = '{"shape": "round"}'
        title = "临时组"
        session = source.sid(title)
        key = plan.fingerprint(f"wx_notif|{session}|{self.when // 600000}|{title}|{source.normalized(text)}")
        self.insert(text, title=title)
        self.store.delete_raw(
            self.history(
                name=title, text=text, kind="notification_message", native=f"wechat:{session}:notif:{key}"
            )
        )
        with (
            patch.object(plan.RawLog, "_records", return_value=[]),
            patch.object(plan.replay_guards, "gaps", return_value=[]),
        ):
            self.assertEqual(self.preview().get("prior_banner"), 1)

    def test_peer_echo_of_owner_export_and_withdrawn_owner(self):
        self.history(actor="self", text="收到")
        self.insert("收到", offset=5000)
        self.store.delete_raw(self.history(actor="self", text="别的内容", offset=14900, native="second"))
        self.insert("接下来画图", offset=15000)
        self.assertEqual(self.preview()["eligible"], 2)

    def test_group_echo_by_different_sender(self):
        self.history(actor="成员甲", text="同意", group=True)
        self.insert("成员乙: 同意", offset=1000)
        self.insert("成员甲: 同意", offset=2000)
        self.assertEqual(self.preview()["eligible"], 1)

    def test_group_count_padding_matches_the_same_room(self):
        self.assertEqual(source.chat_title("星光（ １６ ） 🔕"), ("星光", True))
        self.assertEqual(source.chat_title("星光 (16) 春季"), ("星光 (16) 春季", False))
        self.assertEqual(source.incoming_actor("ＰＥＥＲ"), "peer")

    def test_incoming_identity_recovery_matches_live_banner(self):
        self.insert("SELF：提醒带伞", title="实验房间 (17)")
        self.insert("我: 记得门卡", title="实验房间 (17)")
        self.insert("草图已交", title="另一间（１６） 🔕")
        self.insert("成员甲: 群里见", title="第三间 (8) 🔕")
        self.insert("到门口了", title="self")
        self.assertEqual(self.apply()["created"], 5)
        received = {
            (x["actor"], x["content"]["text"], x["context"]["is_group"])
            for x in self.store.list_raw(agent=False, sources=["wechat"])
        }
        self.assertEqual(
            received,
            {
                ("peer", "提醒带伞", True),
                ("peer", "记得门卡", True),
                ("peer", "草图已交", True),
                ("成员甲", "群里见", True),
                ("peer", "到门口了", False),
            },
        )

    def test_known_older_group_and_quote_and_caption(self):
        self.history(group=True, offset=-7200000)
        self.insert("[3条] [有人@我] 成员乙: 会议记录")
        self.insert("「成员甲：画图」\n好的")
        self.insert("回复 甲: 已办")
        self.assertEqual(self.apply()["created"], 3)
        result = {
            (x["actor"], x["content"]["text"])
            for x in self.store.list_raw(agent=False, sources=["wechat"])
            if x["kind"] == "notification_message"
        }
        self.assertEqual(
            result, {("成员乙", "会议记录"), ("peer", "「成员甲：画图」\n好的"), ("peer", "回复 甲: 已办")}
        )

    def test_malformed_xml_and_control_title_are_not_fatal(self):
        self.insert(title="坏\x07名字")
        self.insert()
        with closing(sqlite3.connect(self.db)) as db:
            db.execute(
                "INSERT INTO record VALUES(1,?,?)",
                (b"<?xml version='1.0'?><plist><broken", self.when / 1000 - 978307200),
            )
            db.commit()
        result = self.preview()
        self.assertEqual((result.get("unsupported"), result["eligible"]), (2, 1))

    def test_legacy_settings_and_local_tier(self):
        self.config.write_text(json.dumps({"ambient_notif_enabled": True, "notif_capture_all": True}))
        self.plugins.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "privacy_overrides": {source.PLUGIN: "local_only"}})
        )
        self.insert()
        self.assertEqual(self.preview()["eligible"], 1)
        self.configure(notif_capture_all_local_only=False)
        with self.assertRaises(ValueError):
            self.preview()

    def test_hard_link_pause_must_not_be_used(self):
        path = self.hub / "privacy_pause.json"
        path.write_text('{"paused_until_ms":0}')
        os.link(path, self.root / "link")
        self.insert()
        with self.assertRaises(ValueError):
            self.preview()

    def test_undo_does_not_count_as_active_coverage(self):
        self.insert()
        self.apply()
        restore.undo(self.hub, self.receipt)
        self.store.rebuild_from_l0()
        self.assertEqual(self.preview().get("withdrawn"), 1)

    def test_inferred_project_only_is_undoable_edited_or_cited_content_is_not(self):
        for i in range(3):
            self.insert("实验结果" + str(i), title="场景" + str(i), offset=i)
        self.apply()
        rows = self.store.list_raw(agent=False, sources=["wechat"])
        with self.store._tx(True) as db:
            for row in rows:
                self.store._promote_episode_project(
                    db, row["episode_id"], "demo", now_ms(), only_raw_id=row["id"]
                )
            db.execute(
                "UPDATE raw_events SET event_json=json_set(event_json,'$.actor','owner-change') WHERE id=?",
                (rows[0]["id"],),
            )
            db.execute(
                "UPDATE raw_events SET event_json=json_remove(event_json,'$.context.project_inferred') WHERE id=?",
                (rows[1]["id"],),
            )
        self.assertEqual(
            restore.undo(self.hub, self.receipt, preview_only=True), {"reversible": 1, "preserved": 2}
        )
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 3)
        self.assertEqual(restore.undo(self.hub, self.receipt), {"reverted": 1, "preserved": 2})

    def test_evidence_of_two_deliveries_separates_short_replies(self):
        import notification_plan as plan

        title = "样本盒"
        text = "蓝色"
        self.insert(text, title=title)
        self.insert(text, title=title, offset=74100)
        sid = source.sid(title)
        fp = plan.fingerprint(f"wx_notif|{sid}|{self.when // 600000}|{title}|{source.normalized(text)}")
        self.history(
            name=title,
            actor=title,
            text=text,
            kind="notification_message",
            offset=200,
            native=f"wechat:{sid}:notif:{fp}",
        )
        self.assertEqual(self.preview().get("recorded"), 1)
        self.assertEqual(self.apply()["created"], 1)
        self.assertEqual(self.preview()["eligible"], 0)
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)
        self.assertEqual(self.preview()["eligible"], 0)

    def test_lone_late_notification_and_redraw_stay_pending(self):
        self.insert("同样的答复", offset=64000)
        self.history(text="同样的答复", kind="notification_message", native="live")
        self.assertEqual(self.preview()["possible_duplicate"], 1)
        self.insert("同样的答复", offset=1800)
        self.insert("同样的答复", offset=1000)
        self.assertEqual(self.preview()["eligible"], 0)

    def test_two_deliveries_never_clear_a_withdrawal(self):
        self.insert("同样的答复", offset=64000)
        self.insert("同样的答复")
        self.store.delete_raw(self.history(text="同样的答复", kind="notification_message", native="live"))
        self.store.rebuild_from_l0()
        self.assertEqual(self.preview()["eligible"], 0)

    def test_concurrent_archive_import_changes_known_sessions(self):
        self.insert("第一条")
        self.insert("第二条", offset=10500)
        original = HubStore.ingest_event

        def concurrent(store, *args, **kwargs):
            saved = original(store, *args, **kwargs)
            if args[0]["t_start"] == self.when:
                self.history(store=store, sid="separate", offset=-172800000)
            return saved

        with patch.object(HubStore, "ingest_event", concurrent), self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)

    def test_owner_keeps_original_time_and_agent_cannot_read_even_after_rebuild(self):
        self.insert(title="Q")
        self.insert("样本已分装", title="🦋")
        self.insert("讯息员: 新的样本", offset=1000)
        self.insert("不相关应用", app=2)
        result = self.preview()
        self.assertEqual((result["scanned"], result["eligible"]), (3, 3))
        self.assertNotIn("样本", json.dumps(result, ensure_ascii=False))
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])
        self.assertFalse(self.receipt.exists())
        self.assertEqual(self.apply()["created"], 3)
        self.assertEqual(self.receipt.stat().st_mode & 0o777, 0o600)
        self.assertNotIn("核对", self.receipt.read_text())
        for cold in (False, True):
            if cold:
                self.store.rebuild_from_l0()
            rows = self.store.list_raw(agent=False, sources=["wechat"])
            self.assertEqual(len(rows), 3)
            self.assertEqual({r["t_start"] for r in rows}, {self.when, self.when + 1000})
            self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
            for row in rows:
                self.assertEqual(row["privacy"]["tier"], "local_only")
                self.assertTrue(row["privacy"]["device_bound"] and row["privacy"]["locked"])
                self.assertEqual(row["context"]["evidence_type"], "os_notification")
                with self.assertRaises(HubStoreError):
                    self.store.get_raw(row["id"], agent=True)
            self.assertEqual(self.preview()["eligible"], 0)
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 3)
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 0)
        self.store.rebuild_from_l0()
        self.assertEqual(self.preview()["eligible"], 0)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

    def test_skip_masked_system_drafts_and_secret(self):
        for text in (
            "[图片]",
            "[文件]",
            "[3条] 发言者: [语音]",
            "[动画表情]",
            "[Sticker]",
            "[视频]",
            "你收到了一条新消息",
            "[草稿]待办",
            "验证码 678123",
            "[有人@我] 发言者: [视频通话]",
        ):
            self.insert(text)
        for name in ("服务通知", "微信团队", "微信", ""):
            self.insert(title=name)
        self.assertEqual(self.preview()["eligible"], 0)

    def test_withdrawal_and_existing_cross_channel_evidence(self):
        self.insert()
        self.insert("撤回的样本", "另一房间")
        self.insert("撤回了一条消息", "另一房间", offset=2500)
        self.insert("可补的消息", "第三房间")
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.when + 250,
                "context": {
                    "session_name": "实验房间",
                    "session_id": source.sid("实验房间"),
                    "bubble_side": "peer",
                },
                "content": {"text": "核对盒子数量"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "test-visible", "source_id": "test-visible-1"},
            }
        )
        self.assertEqual(self.apply()["created"], 1)
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)

    def test_stale_preview_cannot_widen_scope(self):
        self.insert()
        p = self.preview()["plan"]
        self.insert("另一条", offset=1000)
        with self.assertRaises(ValueError):
            restore.apply(self.hub, p, self.receipt)
        self.assertFalse(self.receipt.exists())
        self.config.write_text(
            json.dumps(
                {
                    "ambient_notif_enabled": True,
                    "notif_capture_all_local_only": True,
                    "ambient_exclude_titles": ["实验房间"],
                }
            )
        )
        self.assertEqual(self.preview()["eligible"], 0)

    def test_sleeping_or_disabled_plugin_stops_before_access(self):
        self.insert()
        for path, content in (
            (self.config, "{}"),
            (self.plugins, '{"enabled":{}}'),
            (self.config, "{"),
            (self.plugins, "{"),
        ):
            old = path.read_bytes()
            path.write_text(content)
            with patch.object(source, "read_notifications", side_effect=AssertionError) as access:
                with self.assertRaises(ValueError):
                    self.preview()
                access.assert_not_called()
            path.write_bytes(old)
        set_mode(self.hub, False)
        with self.assertRaises(ValueError):
            self.preview()

    def test_symlink_hardlink_and_unsafe_notification_files_are_not_followed(self):
        self.insert()
        other = self.root / "other"
        os.link(self.db, other)
        with self.assertRaises((ValueError, OSError)):
            self.preview()
        self.db.unlink()
        self.db.symlink_to(other)
        with self.assertRaises((ValueError, OSError)):
            self.preview()

    def test_conflicting_native_identifier_and_future_delivery(self):
        self.insert(native="same")
        self.insert("冲突", native="same")
        self.insert("未来", offset=3600000)
        self.assertEqual(self.preview()["eligible"], 0)

    def test_past_pause_restored_from_history_and_boundary_is_half_open(self):
        for t in [0, 1, 2]:
            self.insert("记录" + str(t), offset=t)
        (self.hub / "privacy_pause_history.json").write_text(
            json.dumps({"paused_until_ms": 0, "intervals": [[self.when, self.when + 1]]})
        )
        (self.hub / "privacy_pause.json").write_text(
            json.dumps(
                {
                    "paused_until_ms": 0,
                    "intervals": [[self.when + 1, self.when + 2]],
                    "archived_intervals": True,
                }
            )
        )
        self.assertEqual(self.apply()["created"], 1)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"])[0]["t_start"], self.when + 2)

    def test_mid_batch_pause_is_reversible_even_while_paused(self):
        self.insert("第一张表")
        self.insert("第二张表", offset=15000)
        original = HubStore.ingest_event

        def toggle(store, *args, **kwargs):
            result = original(store, *args, **kwargs)
            (self.hub / "privacy_pause.json").write_text(
                json.dumps(
                    {
                        "paused_until_ms": now_ms() + 600000,
                        "intervals": [[self.when + 100, now_ms() + 600000]],
                    }
                )
            )
            return result

        with patch.object(HubStore, "ingest_event", toggle), self.assertRaises(ValueError):
            self.apply()
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)
        self.assertEqual(restore.undo(self.hub, self.receipt)["reverted"], 1)

    def test_undo_preserves_edited_rows_and_unrelated_batches(self):
        self.insert("老样本")
        self.insert("已修改的权限", offset=1000)
        self.apply()
        selected = self.store.list_raw(agent=False, sources=["wechat"])[0]["id"]
        self.store.update_raw_privacy(selected, "shareable")
        self.insert("后来的新记录", offset=2000)
        other = self.root / "later.json"
        self.assertEqual(restore.apply(self.hub, self.preview()["plan"], other)["created"], 1)
        self.assertEqual(restore.undo(self.hub, self.receipt), {"reverted": 1, "preserved": 1})
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 2)
        self.assertEqual(restore.undo(self.hub, other)["reverted"], 1)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"])[0]["id"], selected)

    def test_late_banner_after_preview_cancels_before_commit(self):
        self.insert()
        approval = self.preview()["plan"]
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.when,
                "context": {"session_id": source.sid("实验房间"), "session_name": "实验房间"},
                "content": {"text": "核对盒子数量"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-notification", "source_id": "other"},
            }
        )
        with self.assertRaises(ValueError):
            restore.apply(self.hub, approval, self.receipt)
        self.assertFalse(self.receipt.exists())

    def test_multiple_native_records_with_same_words_are_not_silently_collapsed(self):
        self.insert("同一句短答")
        self.insert("同一句短答", offset=34000)
        self.assertEqual(self.apply()["created"], 2)
        self.assertEqual(self.preview()["eligible"], 0)

    def test_conflicting_imported_name_does_not_take_over_a_chat(self):
        self.insert()
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "t_start": self.when - 90000000,
                "context": {"session_id": "other-import", "session_name": "实验房间"},
                "content": {"text": "历史消息"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "test-chat", "source_id": "test-import"},
            }
        )
        self.assertEqual(self.preview()["ambiguous"], 1)

    def test_tombstoned_ocr_record_remains_withdrawn_on_cold_rebuild(self):
        self.insert()
        e = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.when,
                "context": {"session_id": source.sid("实验房间"), "session_name": "实验房间"},
                "content": {"text": "核对盒子数量"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "test-visible", "source_id": "test-deleted"},
            }
        )
        self.store.delete_raw(e["event"]["id"])
        self.assertEqual(self.preview()["eligible"], 0)
        self.store.rebuild_from_l0()
        self.assertEqual(self.preview()["eligible"], 0)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

    def test_middle_dot_title_parsing_preserves_single_internal_and_trims_ui_dots(self):
        self.assertEqual(source.chat_title("项目·讨论"), ("项目·讨论", False))
        self.assertEqual(source.chat_title("项目 · 讨论 (12) 🔕"), ("项目 · 讨论", True))
        self.assertEqual(source.chat_title("A · B · C"), ("A · B · C", False))
        self.assertEqual(source.chat_title("· 项目·讨论 ·"), ("项目·讨论", False))
        self.assertEqual(source.chat_title("··· 项目·讨论 ···"), ("项目·讨论", False))
        self.assertEqual(source.chat_title("项目 ··· 讨论"), ("项目 讨论", False))
        self.assertEqual(source.chat_title("项目 · · 讨论"), ("项目 讨论", False))
        self.assertEqual(source.chat_title("项目 · (12)"), ("项目", True))
        self.assertEqual(source.chat_title("项目 (12) ·"), ("项目", True))
        self.assertEqual(source.chat_title("···"), ("", False))
        self.assertEqual(source.chat_title("·"), ("", False))
        # Exact identities keep U+00B7, U+2022, U+30FB, and plain forms distinct,
        # while spaced U+00B7 shares key/sid with unspaced U+00B7.
        self.assertEqual(source.sid("项目 · 讨论"), source.sid("项目·讨论"))
        ids = {
            source.sid("项目·讨论"),
            source.sid("项目•讨论"),
            source.sid("项目・讨论"),
            source.sid("项目讨论"),
        }
        self.assertEqual(len(ids), 4)
        # Ordinary titles keep their historical IDs.
        self.assertEqual(source.sid("实验房间"), source.legacy_sid("实验房间"))
        self.assertEqual(source.sid("A-B"), source.legacy_sid("A-B"))
        self.assertEqual(source.sid("Dr. Chen"), source.legacy_sid("Dr. Chen"))
        self.insert(title="···")
        self.insert(title="·")
        self.assertEqual(self.preview().get("system"), 2)

    def test_middle_dot_exclusions_fold_confusables_without_broadening_plain_punctuation(self):
        self.configure(ambient_exclude_titles=["项目·讨论", "A-B", "v2.0"])
        for variant in (
            "项目·讨论",
            "项目 · 讨论 (16)",
            "项目•讨论",
            "项目・讨论",
            "项目‧讨论",
            "项目∙讨论",
            "项目⋅讨论",
            "项目讨论",
        ):
            self.insert("私密内容", title=variant)
        self.insert("允许连字符不同", title="AB")
        self.insert("允许点号不同", title="v20")
        self.insert("允许中点不命中连字符", title="A·B")
        result = self.preview()
        self.assertEqual((result.get("excluded"), result["eligible"]), (8, 3))

        # Old stripped exclusions, legacy ambient SID exclusions, and legacy alias-hop exclusions still block.
        self.setUp()
        legacy_a = source.legacy_sid("星云·甲")
        legacy_b = source.legacy_sid("星云·乙")
        self.configure(
            ambient_exclude_titles=["星云丙"],
            exclude_sessions=[legacy_a, "skip-legacy"],
            session_aliases={legacy_b: "skip-legacy"},
        )
        self.insert("甲消息", title="星云·甲")
        self.insert("乙消息", title="星云 · 乙")
        self.insert("丙消息", title="星云·丙")
        res2 = self.preview()
        self.assertEqual((res2.get("excluded"), res2["eligible"]), (3, 0))

    def test_dotted_title_does_not_reroute_into_non_dotted_alias_and_preserves_exact_alias(self):
        plain_sid = source.sid("项目讨论")
        self.history(sid="wx_imp_plain", name="项目讨论", offset=-7200000, native="imp-plain")
        self.configure(
            session_aliases={
                "项目讨论": "wx_imp_plain",
                plain_sid: "wx_imp_plain",
                "核心·组": "wx_imp_dotted",
            }
        )
        self.insert("非同名群消息", title="项目 · 讨论")
        self.insert("显式别名群消息", title="核心 · 组", offset=1000)
        self.assertEqual(self.apply()["created"], 2)
        rows = {
            r["content"]["text"]: (r["context"]["session_id"], r["context"]["session_name"], r["privacy"]["tier"])
            for r in self.store.list_raw(agent=False, sources=["wechat"])
            if r["kind"] == "notification_message"
        }
        self.assertEqual(
            rows["非同名群消息"], (source.sid("项目·讨论"), "项目 · 讨论", "local_only")
        )
        self.assertNotEqual(rows["非同名群消息"][0], "wx_imp_plain")
        self.assertEqual(rows["显式别名群消息"], ("wx_imp_dotted", "核心 · 组", "local_only"))

    def test_middle_dot_legacy_tombstone_redaction_dedup_prior_banner_and_recall(self):
        import notification_plan as plan

        # 1. Legacy tombstone under old stripped SID/name survives cold rebuild.
        tomb_id = self.history(
            sid=source.legacy_sid("项目·讨论"),
            name="项目讨论",
            text="已撤回旧记录",
            kind="visible_message",
            native="old-tomb",
        )
        self.store.delete_raw(tomb_id)
        self.store.rebuild_from_l0()
        self.insert("已撤回旧记录", title="项目·讨论")
        self.assertEqual((self.preview().get("withdrawn"), self.preview()["eligible"]), (1, 0))

        # 2. Redacted record under confusable dot title suppresses unredacted re-import at same timestamp.
        self.setUp()
        redacted_id = self.history(
            sid=source.legacy_sid("设计·评审"),
            name="设计•评审",
            text="[redacted]",
            kind="visible_message",
            native="old-redacted",
        )
        self.store.update_raw_privacy(redacted_id, "redacted")
        self.insert("原始未脱敏文字", title="设计·评审")
        self.assertEqual((self.preview().get("withdrawn"), self.preview()["eligible"]), (1, 0))

        # 3. Cross-channel duplicate suppression across U+2022 OCR record and U+00B7 notification (incl. group sender).
        self.setUp()
        self.history(
            sid=source.sid("研发•核心"),
            name="研发•核心",
            group=True,
            actor="张•三",
            text="方案已确认",
            kind="visible_message",
            native="ocr-dup",
        )
        self.insert("张·三: 方案已确认", title="研发·核心 (12)")
        self.insert("张·三: 方案已确认", title="研发·核心 (12)", offset=20000)
        dup_preview = self.preview()
        self.assertEqual(
            (dup_preview.get("recorded"), dup_preview.get("possible_duplicate"), dup_preview["eligible"]),
            (1, 1, 0),
        )

        # 4. Prior deleted live banner hashed with legacy stripped SID and legacy stripped 1:1 author.
        self.setUp()
        title = "样本·盒"
        text = "旧横幅正文"
        old_sid = source.legacy_sid(title)
        old_fp = plan.fingerprint(f"wx_notif|{old_sid}|{self.when // 600000}|样本盒|{source.normalized(text)}")
        old_banner_id = self.history(
            sid=old_sid,
            name="样本盒",
            text=text,
            kind="notification_message",
            native=f"wechat:{old_sid}:notif:{old_fp}",
        )
        self.store.delete_raw(old_banner_id)
        self.insert(text, title=title)
        with (
            patch.object(plan.RawLog, "_records", return_value=[]),
            patch.object(plan.replay_guards, "gaps", return_value=[]),
        ):
            self.assertEqual((self.preview().get("prior_banner"), self.preview()["eligible"]), (1, 0))

        # 5. Recall protection across middle-dot confusables without affecting unrelated plain punctuation.
        self.setUp()
        self.insert("要被撤回的话", title="星河·组")
        self.insert("撤回了一条消息", title="星河•组", offset=1000)
        self.insert("不应受影响", title="AB", offset=2000)
        self.insert("撤回了一条消息", title="A-B", offset=3000)
        rec_preview = self.preview()
        self.assertEqual((rec_preview.get("withdrawn"), rec_preview["eligible"]), (3, 1))
