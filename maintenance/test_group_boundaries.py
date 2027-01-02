"""Regression checks using only synthetic group receipts in a private Hub."""
from __future__ import annotations

import json
import unittest
from unittest.mock import patch

import group_sources as sources
import notification_source as source
import test_group_recall as fixtures
from test_group_recall import ACTOR, GROUP, OTHER, TEXT


class GroupBoundaryTests(unittest.TestCase):
    setUp = fixtures.GroupRecallTests.setUp
    insert = fixtures.GroupRecallTests.insert
    learn = fixtures.GroupRecallTests.learn
    read = fixtures.GroupRecallTests.read
    target = fixtures.GroupRecallTests.target

    def test_real_tombstones_veto_other_channels_even_after_cold_rebuild(self):
        for n, channel in enumerate(("screen", "archive", "notification", "catchup", "sidebar")):
            room = f"Removed group {n}"
            removed = self.insert(TEXT, ACTOR, channel=channel, group=room)
            self.insert(TEXT, ACTOR, dt=1_000, channel="notification" if n == 0 else "screen", group=room)
            self.store.delete_raw(removed["id"])
        self.insert(OTHER, ACTOR, group="Removed group 2", dt=1_000)
        for rebuild in [False, True]:
            if rebuild:
                self.store.rebuild_from_l0()
            self.assertEqual([x["text"] for x in self.read()["items"]], [OTHER])

    def test_deleted_competing_actor_never_grants_another_speaker(self):
        self.insert(TEXT, ACTOR, channel="notification", dt=-300_000)
        removed = self.insert(TEXT, "Other sender", channel="notification", dt=-120_000)
        self.insert()
        self.assertEqual(self.target()["state"], "unknown")
        self.store.delete_raw(removed["id"])
        for rebuild in (False, True):
            if rebuild:
                self.store.rebuild_from_l0()
            self.assertEqual([x["channel"] for x in self.read()["items"]], ["notification"])
            self.assertEqual(self.read()["summary"]["inferred"], 0)

    def test_withdrawn_collision_is_a_veto_never_an_anchor(self):
        for n, action in enumerate(("delete", "lock")):
            room = f"Avatar room {n}"
            rows = [
                self.insert(TEXT, group=room),
                self.insert(OTHER, ACTOR, group=room, dt=-3_000),
                self.insert("Cedar and oak board counts were adjusted", ACTOR, group=room, dt=-4_000),
                self.insert("The drawers need another coat of paint", "Other sender", group=room, dt=-5_000),
            ]
            self.learn(*[(r, "b") for r in rows])
            self.assertEqual(self.target(room=room)["state"], "unknown")
            if action == "delete":
                self.store.delete_raw(rows[-1]["id"])
            else:
                self.store.update_raw_privacy(rows[-1]["id"], "local_only", lock=True)
            self.assertEqual(self.target(room=room)["state"], "unknown")
            self.store.rebuild_from_l0()
            self.assertEqual(self.target(room=room)["state"], "unknown")
            self.assertNotIn("drawers", json.dumps(self.read()))

    def test_redaction_uses_channel_lag_in_both_directions_and_keeps_other_speakers(self):
        self.when -= 4_000_000
        for channel, lag in (("notification", 600_000), ("catchup", 600_000), ("archive", 1_800_000)):
            for target in (0, 1):
                room = f"Group {channel} {target}"
                banner = self.insert(TEXT, ACTOR, channel=channel, group=room)
                screen = self.insert(TEXT, "peer", group=room, dt=lag)
                self.store.update_raw_privacy((banner, screen)[target]["id"], "redacted")
                self.assertFalse(self.read(room=room)["items"])
        self.insert(TEXT, "Different sender", channel="notification")
        self.assertEqual([r["actor"] for r in self.read()["items"]], ["Different sender"])

    def test_disabling_a_source_never_revives_redacted_text_or_direct_chats(self):
        self.insert()
        event = self.insert(TEXT, ACTOR, channel="notification", dt=-2_000)
        self.store.update_raw_privacy(event["id"], "redacted")
        room = "Contact scope"
        self.insert(OTHER, ACTOR, group=room)
        item = self.insert("Private contact message", ACTOR, channel="notification", group=room,
                           context={"is_group": False}, dt=-300_000)
        for enabled in (False, True):
            self.config.write_text(json.dumps(self.options | {"ambient_notif_enabled": enabled}))
            self.assertFalse(self.read()["items"])
            if not enabled:
                self.store.update_raw_privacy(item["id"], "redacted")
        self.store.delete_raw(item["id"])
        self.store.rebuild_from_l0()
        self.assertFalse(self.read()["items"])

    def test_recall_formats_and_exported_device_are_respected(self):
        for n, notice in enumerate(("A member recalled this message", "A member withdrew a message",
                                    "<revokemsg>synthetic notice</revokemsg>")):
            room = f"Revoke {n}"
            self.insert(TEXT, ACTOR, group=room)
            self.insert(notice, ACTOR, group=room, dt=1_500)
        self.assertFalse(self.read()["items"])
        with patch.object(sources.restore, "_device", return_value="local machine"), \
                patch.object(sources, "default_device_id", return_value="exported"):
            self.insert(TEXT, ACTOR, channel="archive", device="exported")
            self.assertEqual(self.read()["total"], 1)
            self.insert("Test withdrawal", ACTOR, channel="archive", kind="message_recall",
                        context={"recalled": True}, dt=1_500, device="exported")
            self.assertFalse(self.read()["items"])

    def test_whitespace_and_emoji_remain_searchable_in_actor_and_title(self):
        self.insert()
        self.insert(TEXT, "Tester   B", channel="notification", dt=-2_000)
        result = self.target()
        self.assertEqual(result["state"], "inferred")
        self.assertEqual(result["proof"][0]["actor"], ACTOR)
        self.assertEqual(result["proof"][0]["state"], "confirmed")
        self.assertEqual(self.read()["total"], 1)
        room = "👩\u200d💻 工作组"
        for n, name in enumerate(("Tester   B", "👩\u200d💻 A", "测试\u3000乙")):
            self.insert(OTHER, name, group=room, dt=n + 1)
            item = self.read(room=room, sender=name)["items"][0]
            self.assertEqual((item["actor"], item["state"]), (" ".join(name.split()), "confirmed"))
        self.assertEqual(self.read(room=room)["total"], 3)
        for bad in ("Line\nBreak", "\u202eMixed", "x\0y"):
            with self.assertRaises(ValueError):
                self.read(room=bad)

    def test_self_alias_normalization_is_deny_only(self):
        self.config.write_text(json.dumps(self.options | {"self_names": ["OwnerName"]}))
        for i, actor in enumerate(("ＯｗｎｅｒＮａｍｅ", "  OwnerName  ", "Owner\u200dName")):
            room = f"Synthetic owner group {i}"
            self.insert(TEXT, actor, channel="notification", group=room)
            self.insert(TEXT, group=room, dt=1_000)
            self.assertEqual(self.target(room=room)["state"], "unknown")
            self.assertFalse(any(r["actor"] for r in self.read(room=room)["items"]))

    def test_sidebar_keeps_readable_proof_and_only_unique_observations_are_collapsed(self):
        self.insert()
        self.insert(TEXT, ACTOR, channel="sidebar")
        first = self.target()
        self.assertEqual(first["actor"], ACTOR)
        self.assertIn(ACTOR, first["proof"][0]["text"])
        self.assertNotEqual(first["proof"][0]["state"], "confirmed")
        for ch in ("screen", "notification", "sidebar", "archive", "catchup"):
            self.insert(OTHER, ACTOR, channel=ch, dt=20_000)
        report = self.read(query="banner")
        self.assertEqual(report["total"], 1)
        row = report["items"][0]
        self.assertEqual((row["channel"], row["state"]), ("screen", "confirmed"))
        self.assertEqual({p["channel"] for p in row["proof"]}, {"notification", "archive", "sidebar", "catchup"})
        self.assertEqual([p["text"] for p in row["nearby"]], [TEXT])
        self.insert(OTHER, ACTOR, dt=21_000)
        self.assertEqual(sum(r["channel"] == "screen" for r in self.read(query="banner")["items"]), 2)
        self.insert("收到", ACTOR, dt=30_000)
        self.insert("收到", ACTOR, dt=30_000, channel="notification")
        self.assertEqual(self.read(query="收到")["total"], 2)

    def test_self_colon_and_prefixed_sidebar_are_ambiguous(self):
        self.insert(ACTOR + ": " + TEXT, "self", channel="screen")
        self.insert(TEXT, ACTOR, channel="sidebar")
        self.insert(dt=2_000)
        self.assertEqual(self.target()["state"], "unknown")
        self.assertEqual(self.read(sender="我")["total"], 1)
        self.assertEqual(self.read()["total"], 2)

    def test_independent_matching_remains_valid_for_separate_rooms(self):
        self.insert(ACTOR + ": " + TEXT, "self", channel="screen", group="Other group")
        self.insert(TEXT, ACTOR, channel="sidebar")
        self.insert(dt=2_000)
        self.assertEqual(self.target(room=GROUP)["state"], "inferred")


    def test_only_explicitly_watched_group_can_recall_on_a_fresh_configuration(self):
        scoped = {
            "group_recall_enabled": True,
            "ambient_ocr_enabled": True,
            "ambient_watch_titles": [GROUP],
            "ambient_notif_enabled": True,
            "sidebar_previews_enabled": True,
            "notification_catchup_enabled": True,
        }
        self.config.write_text(json.dumps(scoped))
        self.insert()
        self.insert(TEXT, ACTOR, channel="notification", dt=-1_000)
        self.insert(TEXT, "Ignored", channel="sidebar")
        self.insert(TEXT, "Ignored", channel="catchup")
        self.insert(TEXT, "Wrong member", channel="notification", session="other@chatroom")
        self.insert(OTHER, ACTOR, group=GROUP, session="other@chatroom")
        self.insert(OTHER, ACTOR, group=GROUP.replace(" ", ""))
        self.insert(OTHER, ACTOR, group="Other room")
        result = self.read()
        self.assertEqual(result["summary"]["channels"], {"screen": 1, "notification": 1})
        self.assertEqual(self.target()["actor"], ACTOR)
        self.assertEqual(self.read()["total"], 1)
        for delta in ({"ambient_exclude_titles": [GROUP]}, {"ambient_watch_titles": ["Not here"]},
                      {"session_tiers": {source.sid(GROUP): "redacted"}}):
            self.config.write_text(json.dumps(scoped | delta))
            self.assertFalse(self.read()["items"])
        for delta in ({"ambient_watch_titles": []}, {"ambient_ocr_enabled": False},
                      {"group_recall_enabled": False}, {"ambient_watch_titles": ["  "]}):
            self.config.write_text(json.dumps(scoped | delta))
            with self.assertRaises(ValueError):
                self.read()

    def test_notification_opt_out_survives_selection_and_fallback_needs_a_real_group(self):
        self.insert(TEXT, ACTOR, channel="notification")
        self.insert()
        options = {"group_recall_enabled": True, "ambient_watch_titles": [GROUP], "ambient_notif_enabled": False}
        self.config.write_text(json.dumps(options))
        self.assertEqual(self.target()["state"], "unknown")
        self.insert(OTHER, ACTOR, channel="screen", context={"is_group": False})
        self.assertFalse(self.read()["items"])


    def test_only_avatar_is_quarantined_after_old_withdrawal(self):
        for n, action in enumerate(("delete", "lock", "recall")):
            group = f"Veto control {n}"
            old = -10 * sources.DAY
            removed = self.insert("Unrelated project from ten days ago", ACTOR, group, dt=old)
            bubble = self.insert(group=group)
            for channel in ("notification", "sidebar", "archive"):
                self.insert(TEXT, ACTOR, group, channel, dt=-1_000)
            confirmed = self.insert(OTHER, ACTOR, group, dt=30_000)
            self.insert(OTHER, ACTOR, group, "notification", dt=29_000)
            self.learn((removed, "a"), (bubble, "a"), (confirmed, "a"))
            if action == "delete":
                self.store.delete_raw(removed["id"])
            elif action == "lock":
                self.store.update_raw_privacy(removed["id"], "local_only", lock=True)
            else:
                self.insert("Another member recalled a message", "Other", group,
                            dt=old + 30_000, kind="message_recall")
            for cold in (False, True):
                if cold:
                    self.store.rebuild_from_l0()
                result = self.target(room=group)
                self.assertEqual((result["state"], result["actor"]), ("inferred", ACTOR))
                self.assertNotIn("avatar", result["routes"])
                self.assertEqual(self.read(room=group)["total"], 2)

    def test_long_emoji_names_are_not_opaque_identifiers(self):
        family = "👨\u200d👩\u200d👧\u200d👦🏠 Group"
        launch = "🎉🚀✨🔥💡 Launch"
        more = "🍏🍉🥕🍓🍐🥝🍅🍊 Market"
        for title in (family, launch, more):
            self.insert(OTHER, ACTOR, title)
        self.config.write_text(json.dumps(self.options | {"ambient_exclude_titles": ["Unrelated group"]}))
        self.assertEqual(self.read()["total"], 3)
        self.config.write_text(json.dumps(self.options | {"ambient_exclude_titles": [family.replace("🏠", "🏠️")]}))
        self.assertEqual(self.read()["total"], 2)
        self.assertFalse(self.read(room="Group")["items"])
        hidden_id = source.sid(launch.replace("✨", "✨️"))
        self.config.write_text(json.dumps(self.options | {"session_tiers": {hidden_id: "redacted"}}))
        self.assertFalse(self.read(room="Launch")["items"])
        self.assertEqual(self.read(room="Group")["total"], 1)

    def test_native_exported_withdrawal_without_mode_only_suppresses_local_source(self):
        with patch.object(sources.restore, "_device", return_value="local machine"), \
                patch.object(sources, "default_device_id", return_value="exported"):
            self.insert(TEXT, ACTOR, channel="archive", device="exported")
            for device in ("unrelated device", "exported"):
                self.insert("Message withdrawn", "system", channel="archive", kind="message_recall",
                            device=device, dt=2_000, context={"recalled": True, "capture_mode": None})
                self.assertEqual(self.read()["total"], int(device == "unrelated device"))
            self.store.rebuild_from_l0()
            self.assertFalse(self.read()["items"])

    def test_withdrawn_self_alias_suppresses_outgoing_only(self):
        self.config.write_text(json.dumps(self.options | {"self_names": ["Example author"]}))
        for n, source_index in enumerate((0, 1)):
            group = f"Owner messages {n}"
            messages = (self.insert(TEXT, "self", group),
                        self.insert(TEXT, "Ｅxample   Author", group, "archive", dt=-2_000))
            self.insert(TEXT, ACTOR, group, "notification", dt=-1_000)
            self.store.delete_raw(messages[source_index]["id"])
            for cold in (False, True):
                if cold:
                    self.store.rebuild_from_l0()
                self.assertEqual([x["actor"] for x in self.read(room=group)["items"]], [ACTOR])


    def test_review_rechecks_legacy_pause_flags_and_active_intervals(self):
        self.insert()
        path = self.root / "privacy_pause.json"
        for obj in ({"paused": True}, {"paused_until_ms": self.when + 3_600_000},
                    {"paused": 1}, {"paused": True, "until_ms": False},
                    {"paused_until_ms": 0, "intervals": [[self.when + 20_000, self.when + 300_000]]}):
            path.write_text(json.dumps(obj))
            with self.subTest(fields=sorted(obj)), self.assertRaises(ValueError):
                self.read()
        for obj in ({"paused": False}, {"paused": True, "until_ms": self.when - 1}):
            path.write_text(json.dumps(obj))
            self.assertEqual(self.read()["total"], 1)

    def test_link_directory_permission_change_cancels_in_flight_result(self):
        self.learn((self.insert(), "a"))
        def revoke(_):
            self.links.parent.chmod(0o775)
            return "unsafe"
        try:
            with self.assertRaises(ValueError):
                sources.checked_read(self.root, revoke)
        finally:
            self.links.parent.chmod(0o700)


    def test_joiners_require_visible_neighboring_symbols(self):
        for title in ("\u200d", "\u200d\u200d", "\ufe0f", "\u200d研发群", "研发群\u200d", "研\u200d发"):
            self.config.write_text(json.dumps({"group_recall_enabled": True, "ambient_watch_titles": [title]}))
            with self.subTest(title=title), self.assertRaises(ValueError):
                self.read()
        for title in ("👨‍👩‍👧‍👦 家庭群", "👩🏽‍💻 协作", "❤️‍🔥 设计"):
            self.config.write_text(json.dumps({"group_recall_enabled": True, "ambient_watch_titles": [title]}))
            self.insert(TEXT, ACTOR, group=title)
            self.assertEqual([x["room"] for x in self.read()["items"]], [title])

    def test_old_folded_direct_label_only_vetoes_its_own_ambient_id(self):
        title = "研发群（核心）"
        self.config.write_text(json.dumps({"group_recall_enabled": True, "ambient_watch_titles": [title]}))
        self.insert(TEXT, ACTOR, group=title)
        self.insert(OTHER, ACTOR, group=source.display(title), session="other@chatroom",
                    channel="notification", context={"is_group": False}, dt=-3_000)
        self.assertEqual(self.read()["total"], 1)
        old = self.insert(OTHER, ACTOR, group=source.display(title), session=source.sid(title),
                          channel="notification", context={"is_group": False}, dt=-1_000)
        self.assertFalse(self.read()["items"])
        self.store.delete_raw(old["id"])
        self.store.rebuild_from_l0()
        self.assertFalse(self.read()["items"])

    def test_exact_watched_titles_keep_fullwidth_punctuation_without_granting_aliases(self):
        titles = ["研发群（核心）", "项目组：2026", "产品，设计", "测试\u3000群", "产品×设计", "协作…小组"]
        for text in titles:
            self.insert(TEXT, "peer", text)
            self.insert(TEXT, ACTOR, text, "notification", dt=-2_000)
            self.insert(OTHER, ACTOR, source.display(text), dt=-5_000)
            self.insert(OTHER, ACTOR, text, session="alias@chatroom")
        self.config.write_text(json.dumps({"ambient_watch_titles": titles, "group_recall_enabled": True}))
        rows = self.read()["items"]
        self.assertCountEqual([r["room"] for r in rows], titles)
        self.assertTrue(all(r["state"] == "inferred" and r["text"] == TEXT for r in rows))
        for bad in ("研发群（１２）", "A (42)", "测试  群", "\u202e名称", "A\0B", "截断…", "🔕", "A\nB"):
            self.config.write_text(json.dumps({"ambient_watch_titles": [bad], "group_recall_enabled": True}))
            with self.subTest(title=bad), self.assertRaises(ValueError):
                self.read()
