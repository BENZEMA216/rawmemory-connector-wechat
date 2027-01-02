"""Only synthetic chats and local temporary Hubs. Never touches the installed store."""
from __future__ import annotations

import hmac
import json
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import group_recall as recall
import group_sources as sources
import notification_source as source
import sidebar_previews as side
from context_hub.models import now_ms
from context_hub.personal_mode import set_mode
from context_hub.store import HubStore

GROUP = "Synthetic Studio"
TEXT = "The first prototype review is scheduled for Wednesday"
OTHER = "Blue banner layout samples for the next review"
ACTOR = "Tester B"


class GroupRecallTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        env = patch.dict(os.environ, {"CONTEXT_HUB_DEVICE_ID": "test-mac", "HOME": str(self.root)})
        env.start()
        self.addCleanup(env.stop)
        self.store = HubStore(self.root)
        self.addCleanup(self.store.close)
        self.config = self.root / "plugin_configs" / (source.PLUGIN + ".json")
        self.config.parent.mkdir(exist_ok=True)
        self.state = self.root / "plugins/plugins_state.json"
        self.state.parent.mkdir(exist_ok=True)
        self.state.write_text(json.dumps({"enabled": {source.PLUGIN: True}}))
        self.links = self.root / "plugin_state" / source.PLUGIN / "sender_links.json"
        self.links.parent.mkdir(parents=True, exist_ok=True)
        self.options = {
            "ocr_capture_all_local_only": True, "group_recall_enabled": True,
            "sidebar_previews_enabled": True, "notification_catchup_enabled": True,
            "notif_capture_all_local_only": True, "local_archive_dirs": [str(self.root / "fixtures")],
        }
        set_mode(self.root, True)
        self.config.write_text(json.dumps(self.options))
        self.when = now_ms() - 91_000
        self.sequence = 0

    def insert(self, text=TEXT, actor="peer", group=GROUP, channel="screen", *, dt=0,
               session=None, device="test-mac", context=None, privacy=None, **kwargs):
        self.sequence += 1
        when = self.when + dt
        sid = session or source.sid(group)
        suffix = f"{self.sequence:020x}"
        row = source.Notice(suffix, when, group, text)
        data = side.plan.event(row, sid, group, actor, True, text)
        if channel == "screen":
            data["kind"] = "visible_message"
            data["context"].update(capture_mode="apple_vision_ocr_native_app", bubble_side="peer",
                                   evidence_type="visible_screen")
            if actor == "self":
                data["context"]["bubble_side"] = "self"
            if actor == "peer":
                data["context"]["sender_evidence"] = "unknown"
            data["provenance"] = {"source_id": f"wechat:{sid}:ocr:{suffix}", "connector": "wechat-vision-ocr"}
        elif channel == "notification":
            data["context"]["capture_mode"] = "macos_notification_ax_native_app"
            data["provenance"]["source_id"] = f"wechat:{sid}:notif:{suffix}"
        elif channel == "sidebar":
            preview = side.Preview(source.Notice("wechat:sidebar:" + suffix, when - 1000, group, actor + ": " + text),
                                   when + 59_000, sid, group, False, 1)
            data = preview.event(when + 60_000, device)
        elif channel == "archive":
            data["kind"] = "message"
            data["context"].update(capture_mode="wechat_local_archive_import", evidence_type="local_archive")
            data["provenance"] = {"source_id": f"wechat:{sid}:{suffix}", "connector": "chat-for-agent/wechat"}
        if channel in ("notification", "screen"):
            data["privacy"].pop("device_bound")
        data["device_id"] = device
        data["context"].update(context or {})
        data["privacy"].update(privacy or {})
        return self.store.ingest_event(dict(data, **kwargs))["event"]

    def learn(self, *entries):
        links = {"version": 1, "salt": "17" * 32, "rows": []}
        for event, avatar in entries:
            time, receipt = event["t_start"], event["provenance"]["source_id"]
            payload = f"receipt\x1f{receipt}\x1f{time}".encode()
            key = hmac.new(bytes.fromhex(links["salt"]), payload, "sha256").hexdigest()
            links["rows"].append({"key": key, "avatar": avatar * 64, "at": time})
        self.links.write_text(json.dumps(links))
        self.links.chmod(0o600)

    def read(self, **query):
        return recall.search(self.root, query)

    def target(self, **query):
        matches = [r for r in self.read(**query)["items"] if r["channel"] == "screen" and r["text"] == TEXT]
        self.assertEqual(len(matches), 1)
        return matches[0]

    def test_later_confirmations_help_earlier_bubble_without_rewriting_history(self):
        target = self.insert()
        first = self.insert(OTHER, ACTOR, dt=1_000)
        second = self.insert("Please retain the new charts for synthesis", ACTOR, dt=58_000)
        self.assertEqual(self.target()["state"], "unknown")
        self.learn((target, "a"), (first, "a"), (second, "a"))
        with self.store._tx(False) as conn:
            before = conn.execute("SELECT * FROM raw_events ORDER BY id").fetchall()
        item = self.target()
        self.assertEqual((item["state"], item["actor"]), ("inferred", ACTOR))
        self.assertIn("avatar", item["routes"])
        self.assertEqual(self.target(sender="tester b")["text"], TEXT)
        self.assertFalse(any(x["text"] == TEXT for x in self.read(include_inferred=False, sender=ACTOR)["items"]))
        with self.store._tx(False) as conn:
            self.assertEqual(before, conn.execute("SELECT * FROM raw_events ORDER BY id").fetchall())
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
        self.store.delete_raw(first["id"])
        self.assertEqual(self.target()["state"], "unknown")
        self.assertEqual(self.target()["actor"], "")

    def test_notification_withdrawal_and_channel_switch_revoke_the_suggestion(self):
        self.insert()
        witness = self.insert(actor=ACTOR, channel="notification", dt=-2_000)
        self.assertEqual(self.target()["state"], "inferred")
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertIn("notification", self.target()["routes"])
        self.config.write_text(json.dumps(self.options | {"ambient_notif_enabled": False}))
        self.assertEqual(self.target()["state"], "unknown")
        self.config.write_text(json.dumps(self.options))
        self.store.delete_raw(witness["id"])
        self.assertFalse(any(x["actor"] == ACTOR for x in self.read()["items"]))

    def test_same_name_another_session_or_machine_is_not_evidence(self):
        self.insert()
        self.insert(actor=ACTOR, channel="notification", session="test-room-b", dt=-1_000)
        self.insert(actor=ACTOR, channel="catchup", device="other-mac", dt=-2_000)
        self.assertEqual(self.target()["state"], "unknown")

    def test_repeated_avatar_conflict_and_self_identity_stop_learning(self):
        rows = [self.insert(), self.insert(OTHER, ACTOR, dt=5_000),
                self.insert("Second manifest is ready", ACTOR, dt=58_000),
                self.insert("I have the third manifest", "Member C", dt=76_000)]
        self.learn(*[(r, "b") for r in rows])
        self.assertEqual(self.target()["state"], "unknown")
        self.assertEqual(self.target()["actor"], "")
        self.insert("Direct my own response", "self", dt=1_000)
        self.assertEqual(self.read(sender="我")["items"][0]["actor"], "self")

    def test_group_and_text_search_and_adjacent_turns_use_only_authorized_rooms(self):
        self.insert()
        self.insert(OTHER, ACTOR, dt=1_000)
        self.insert("unrelated new schedule", ACTOR, group="Other Room", dt=500)
        self.insert("Earlier prototype review", "Sample", dt=-31 * 86400000)
        result = self.read(room="synthetic", query="review  wednesday")
        self.assertEqual(len(result["items"]), 1)
        self.assertEqual([x["text"] for x in result["items"][0]["nearby"]], [OTHER])
        self.assertNotIn("Earlier", json.dumps(self.read()))
        self.assertNotIn("unrelated", json.dumps(result))
        self.assertEqual(len(self.read(query="studio")["items"]), 2)
        self.assertEqual(len(self.read(query="tester b")["items"]), 2)

    def test_recall_is_canonical_opt_in_only_and_has_no_raw_stdout(self):
        self.insert()
        self.assertNotIn(TEXT, json.dumps(recall.status(self.root)))
        for update in ({"group_recall_enabled": False}, {"group_recall_enabled": 1},
                       {"ambient_ocr_enabled": False}, {"ocr_capture_all_local_only": False},
                       {"default_allowed_tier": "redacted"}):
            self.config.write_text(json.dumps(self.options | update))
            with self.assertRaises(ValueError):
                self.read()
        self.config.write_text(json.dumps(self.options))
        set_mode(self.root, False)
        with self.assertRaises(ValueError):
            self.read()
        set_mode(self.root, True)
        legacy = self.root / "inbox/chat/chat_allowlist.json"
        legacy.parent.mkdir(parents=True, exist_ok=True)
        self.config.replace(legacy)
        with self.assertRaises(ValueError):
            self.read()
        self.assertFalse(self.config.exists())

    def test_controls_checked_again_before_results_leave_query(self):
        self.insert()
        original = recall.resolve

        def revoke(signals):
            self.config.write_text(json.dumps(self.options | {"ambient_exclude_titles": [GROUP]}))
            return original(signals)

        with patch.object(recall, "resolve", revoke), self.assertRaises(ValueError):
            self.read()
        self.assertEqual(self.read()["items"], [])

    def test_an_untrusted_ledger_cannot_supply_a_name(self):
        rows = [self.insert(), self.insert(OTHER, ACTOR, dt=300),
                self.insert("Third group review notice", ACTOR, dt=55_000)]
        self.learn(*[(r, "c") for r in rows])
        self.assertEqual(self.target()["state"], "inferred")
        self.links.chmod(0o644)
        self.assertEqual(self.target()["state"], "unknown")
        self.links.chmod(0o600)
        raw = self.links.read_text()
        for corrupted in (raw[:-1], '{"version":1,' + raw[1:], raw.replace('"version": 1', '"version": true')):
            self.links.write_text(corrupted)
            self.assertEqual(self.target()["state"], "unknown")
        self.links.write_text(raw)
        other = self.root / "hardlink"
        os.link(self.links, other)
        self.assertEqual(self.target()["state"], "unknown")

    def test_privacy_legacy_alias_hidden_after_replay(self):
        self.insert()
        legacy = self.root / "inbox/chat/chat_allowlist.json"
        legacy.parent.mkdir(parents=True, exist_ok=True)
        legacy.write_text(json.dumps({"session_aliases": {source.sid(GROUP): "example_id", "example_id": "last"},
                                      "session_tiers": {"last": "redacted"}}))
        self.assertEqual(self.read()["items"], [])
        self.store.rebuild_from_l0()
        self.assertEqual(self.read()["items"], [])


    def test_damage_in_one_source_never_exposes_content_of_an_excluded_signal(self):
        self.insert()
        for i, plain in enumerate(("<revokemsg>withdrawn</revokemsg>", "Bearer " + "q" * 31,
                                   "[拍了拍] synthetic action", "[草稿] not sent", "[语音]")):
            self.insert(plain, ACTOR, dt=i + 10, group="Only synthetic exclusions")
        self.assertEqual([x["text"] for x in self.read()["items"]], [TEXT])

    def test_five_paths_agree_visible_summaries_are_not_duplicated(self):
        self.insert()
        for channel in ("archive", "notification", "catchup", "sidebar"):
            self.insert(actor=ACTOR, channel=channel)
        result = self.read()
        self.assertEqual(len(result["items"]), 1)
        item = self.target()
        self.assertEqual((item["actor"], item["state"]), (ACTOR, "inferred"))
        self.assertEqual(set(item["routes"]), {"notification", "catchup", "archive", "sidebar"})
        self.assertEqual(result["summary"]["screen_peers"], 1)
        self.assertEqual(len(item["proof"]), 4)
        self.assertEqual(sum(result["summary"]["channels"].values()), 5)
        self.insert(actor="Other tester", channel="notification", dt=2_000)
        self.assertEqual((self.target()["state"], self.target()["actor"]), ("unknown", ""))

    def test_sidebar_is_scoped_by_confirmed_group_fine_time_and_no_ellipsis(self):
        self.insert(actor=ACTOR, channel="sidebar")
        self.assertEqual(self.read()["items"], [])
        self.insert()
        self.assertEqual(self.target()["routes"], ["sidebar"])
        self.config.write_text(json.dumps(self.options | {"sidebar_previews_enabled": False}))
        self.assertEqual(self.target()["state"], "unknown")
        self.config.write_text(json.dumps(self.options))
        self.insert(text=OTHER, actor=ACTOR, channel="sidebar", context={"truncated": True})
        self.insert(text=OTHER, dt=3_000)
        self.insert(text="The new building has three primary entrances", actor=ACTOR, channel="sidebar",
                    context={"source_end_ms": self.when + 3600000})
        self.insert(text="The new building has three primary entrances", dt=4_000)
        self.assertEqual({item["text"] for item in self.read(pending=True)["items"]},
                         {OTHER, "The new building has three primary entrances"})

    def test_deleted_greeting_does_not_hide_other_people_or_unrelated_dates(self):
        deleted = self.insert("谢谢", "Member A", dt=-2_000)
        self.insert("谢谢", "Member B", dt=-1_000)
        self.insert("谢谢", "Member A", dt=-sources.DAY)
        self.store.delete_raw(deleted["id"])
        self.assertEqual([x["actor"] for x in self.read()["items"]], ["Member B", "Member A"])

    def test_no_aliasing_across_concrete_session_ids_and_no_private_sender_search(self):
        self.insert()
        self.insert(actor=ACTOR, channel="archive", session="test@chatroom", dt=1_000)
        self.assertEqual(self.target()["actor"], "")
        self.insert(actor="Other", channel="notification", context={"is_group": False},
                    group="Personal example")
        self.assertEqual(self.read(room="personal")["items"], [])

    def test_revoke_during_lookup_blocks_result_even_with_old_sqlite_snapshot(self):
        event = self.insert()
        original = recall.resolve

        def remove(signals):
            self.store.delete_raw(event["id"])
            return original(signals)

        with patch.object(recall, "resolve", remove), self.assertRaises((ValueError, OSError)):
            self.read()
        self.assertFalse(self.read()["items"])

    def test_cold_rebuild_and_closed_hub_leave_no_files_or_new_rows(self):
        target = self.insert()
        self.insert(actor=ACTOR, channel="catchup", dt=-3_000)
        self.assertEqual(self.target()["routes"], ["catchup"])
        self.store.rebuild_from_l0()
        self.store.close()

        def snapshot():
            return {p.relative_to(self.root): (p.stat().st_mtime_ns, p.stat().st_size)
                    for p in self.root.rglob("*") if p.is_file()}

        before = snapshot()
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertEqual(snapshot(), before)
        self.assertNotIn(target["id"], json.dumps(self.read()))

    def test_filters_are_typed_and_limits_prevent_unbounded_responses(self):
        for bad in ({"query": 123}, {"room": ["x"]}, {"pending": 1}, {"sender": True},
                    {"query": "q" * 129}, {"offset": -1}, {"offset": True}, {"namespace": "other"}):
            with self.assertRaises(ValueError):
                self.read(**bad)
        with self.store.batch_write():
            for i in range(27):
                self.insert(text=f"Example numbered record {i:03}", dt=i)
        page = self.read()
        self.assertEqual((page["total"], len(page["items"])), (27, 24))
        self.assertEqual(len(self.read(offset=24)["items"]), 3)
        self.assertTrue(all(x["actor"] == "" for x in self.read(pending=True)["items"]))

    def test_malformed_or_disabled_plugin_never_uses_legacy_permission(self):
        self.insert()
        for malformed in ('{"enabled": []}', '{"enabled": {},"enabled": {}}',
                          '{"enabled":{"rawmemory-connector-wechat":true},"daemon_desired":{"rawmemory-connector-wechat":1}}'):
            self.state.write_text(malformed)
            with self.assertRaises(ValueError):
                self.read()


    def test_withheld_receipt_can_only_suppress_compatible_observations(self):
        private = {"pii_tags": ["user_local_only_domain"], "locked": True, "tier": "local_only"}
        self.insert(TEXT, "Member A", privacy=private)
        self.insert(TEXT, "Member B", dt=-10)
        self.insert(TEXT, "Member A", dt=-sources.DAY)
        self.insert(TEXT, "peer", dt=2)
        self.assertEqual([x["actor"] for x in self.read()["items"]], ["Member B", "Member A"])

    def test_erasure_of_learning_while_reading_never_returns_previous_actor(self):
        a = self.insert()
        b = self.insert(OTHER, ACTOR, dt=5_000)
        c = self.insert("A third message about a test project", ACTOR, dt=40_000)
        self.learn((a, "a"), (b, "a"), (c, "a"))
        self.assertEqual(self.target()["state"], "inferred")
        original = recall.resolve

        def forget(signals):
            self.links.unlink()
            return original(signals)

        with patch.object(recall, "resolve", forget), self.assertRaises(ValueError):
            self.read()
        self.assertEqual(self.target()["state"], "unknown")


    def test_chat_module_and_personal_approval_are_rechecked_without_repair(self):
        self.insert()
        builtin = self.root / "builtin_modules_config.json"
        for chat in ({"enabled": False}, {"privacy_tier": "redacted"}, {"enabled": 1}, ["chat"]):
            control = json.dumps({"modules": {"chat": chat}})
            builtin.write_text(control)
            with self.assertRaises(ValueError):
                self.read()
            self.assertEqual(control, builtin.read_text())
        builtin.write_text('{"modules":{"chat":{"enabled":true,"privacy_tier":"local_only"}}}')
        self.assertEqual(len(self.read()["items"]), 1)
        (self.root / "personal_mode.json").write_text('{"version":1,"enabled":false,"enabled":true}')
        with self.assertRaises(ValueError):
            self.read()


    def test_borrowed_actor_or_ambiguous_title_does_not_reinforce_another_guess(self):
        self.insert()
        self.insert(TEXT, ACTOR, dt=-2_000, context={"sender_evidence": "continuous_bubble"})
        self.insert(TEXT, ACTOR, dt=-4_000, context={"title_evidence": "confirmed_across_gap"})
        self.insert(TEXT, ACTOR, dt=-6_000, context={"sender_evidence": "inferred"})
        self.assertEqual(self.read()["summary"]["inferred"], 0)
        self.assertEqual(self.read(sender=ACTOR)["items"], [])

    def test_latest_clear_label_from_same_receipt_is_usable_without_a_second_store(self):
        self.insert()
        self.insert(TEXT, ACTOR, dt=-3_000, context={"sender_evidence": "later_label"})
        self.assertEqual(self.read()["summary"]["inferred"], 1)
        self.assertEqual(self.read()["summary"]["confirmed"], 1)


    def test_sidebar_actual_writer_then_screen_observation_and_cold_rebuild(self):
        import datetime
        self.when = (now_ms() // 60_000 - 4) * 60_000 + 20_000
        label = datetime.datetime.fromtimestamp(self.when / 1000).strftime("%Y/%m/%d %H:%M")
        row = {"title": GROUP, "summary": ACTOR + ": " + TEXT, "timeLabel": label, "truncated": False}
        receipt = side.accept(self.root, {"rows": [row], "observed": now_ms()})
        self.assertEqual(receipt["created"], 1)
        self.assertEqual(self.read()["items"], [])
        self.insert()
        self.assertEqual(self.target()["routes"], ["sidebar"])
        self.store.rebuild_from_l0()
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])

    def test_catchup_writer_matches_synthetic_delivered_group_notification(self):
        import plistlib
        import sqlite3
        from contextlib import closing

        import notification_catchup as catchup

        db_file = self.root / "fixture-notices.db"
        req = {"titl": GROUP + " (18)", "body": ACTOR + ": " + TEXT, "iden": "sample-notification-02"}
        data = plistlib.dumps({"req": req}, fmt=plistlib.FMT_BINARY)
        with closing(sqlite3.connect(db_file)) as db:
            db.execute("CREATE TABLE app(app_id INTEGER, identifier TEXT)")
            db.execute("INSERT INTO app VALUES(1, 'com.tencent.xinWeChat')")
            db.execute("CREATE TABLE record(app_id INTEGER, data BLOB, delivered_date REAL)")
            db.execute("INSERT INTO record VALUES(1,?,?)", (data, self.when / 1000 - source.APPLE_EPOCH))
            db.commit()
        with patch.object(source, "NOTIFICATIONS", db_file):
            self.assertEqual(catchup.run_catchup(self.root)["created"], 1)
            self.assertEqual(catchup.run_catchup(self.root)["created"], 0)
        self.insert(dt=30_000)
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertEqual(self.target()["routes"], ["catchup"])
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])

    def test_actual_owner_archive_then_same_session_display_and_undo(self):
        import local_archive as archive

        room = "90123@chatroom"
        fixture = tempfile.TemporaryDirectory()
        self.addCleanup(fixture.cleanup)
        export = Path(fixture.name).resolve()
        self.config.write_text(json.dumps(self.options | {"local_archive_dirs": [str(export)]}))
        payload = {
            "meta": {"type": "group", "platform": "wechat", "name": GROUP, "groupId": room},
            "members": [{"platformId": "member", "accountName": ACTOR, "isSelf": False}],
            "messages": [{"type": 1, "serverId": "test-event", "sender": "member",
                          "timestamp": self.when // 1000, "content": TEXT}],
        }
        (export / "group.json").write_text(json.dumps(payload))
        result = archive.apply(self.root)
        self.assertEqual(result["created"], 1)
        self.insert(session=room, dt=10_000)
        self.assertEqual(self.target()["routes"], ["archive"])
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
        archive.undo(self.root, receipt_id=result["receipt_id"])
        self.assertFalse(self.read(sender=ACTOR)["items"])


    def test_excluded_alternate_presentation_id_cannot_be_reintroduced_by_a_real_session_id(self):
        group = "Synthetic workstation ☀"
        denied = source.sid(group + "\ufe0f")
        self.assertNotEqual(source.sid(group), denied)
        self.insert(group=group, session="8123@chatroom")
        self.insert(OTHER, ACTOR, group="A separate synthetic room")
        self.config.write_text(json.dumps(self.options | {"session_tiers": {denied: "redacted"}}))
        self.assertEqual([x["text"] for x in self.read()["items"]], [OTHER])

    def test_latin_middle_dot_legacy_id_exclusion_survives_later_alias(self):
        room = "Members·Review"
        self.insert(group=room, session="8123@chatroom")
        self.config.write_text(json.dumps(self.options | {"session_tiers": {source.legacy_sid(room): "redacted"}}))
        self.assertEqual(len(self.read()["items"]), 0)
