"""End-to-end ablation on synthetic Chinese group receipts, including all search pages."""
from __future__ import annotations

import json
import unittest

import test_group_recall as fixtures


class GroupRoutesTests(unittest.TestCase):
    setUp = fixtures.GroupRecallTests.setUp
    insert = fixtures.GroupRecallTests.insert
    learn = fixtures.GroupRecallTests.learn
    read = fixtures.GroupRecallTests.read

    def test_same_text_in_other_rooms_never_teaches_the_current_room(self):
        # Every target starts with an unreadable nickname. The same sentences
        # recur in other rooms under different names. Labels are held out.
        names = ("样本甲", "云朵 02", "Beta 乙", "木星🌱", "设计 G", "Trial Z")
        channels = ("notification", "catchup", "sidebar", "archive")
        cases = (*channels, "combined", "avatar", "greeting", "conflict",
                 "shared", "cropped", "expired", "other-room")
        targets, links = {}, []
        base = "新样稿已经放入明天下午的评审清单"
        self.when -= 120_000
        with self.store.batch_write():
            for i, name in enumerate(names):
                rival = names[(i + 1) % len(names)]
                for code, case in enumerate(cases):
                    room = f"测试组 {i} 方案 {code}"
                    text = "收到" if case == "greeting" else base
                    target = self.insert(text, "peer", room)
                    targets[room, text] = (case, name)
                    if case in channels or case == "combined":
                        for route in channels if case == "combined" else (case,):
                            self.insert(text, name, room, route, dt=-500)
                    elif case in ("avatar", "shared"):
                        # Even the opaque token is intentionally reused across
                        # rooms to exercise the resolver's room isolation.
                        links.append((target, "b"))
                        for j, body in enumerate(("配色说明附在第二页", "纸质版本一共准备三份")):
                            actor = rival if case == "shared" and j == 1 else name
                            links.append((self.insert(body, actor, room, dt=30_000 + j * 5000), "b"))
                    elif case in ("greeting", "conflict"):
                        self.insert(text, name, room, "notification", dt=-1000)
                        if case == "conflict":
                            self.insert(text, rival, room, "notification", dt=-2000)
                    elif case == "cropped":
                        self.insert(text, name, room, "sidebar", context={"truncated": True})
                    elif case == "expired":
                        self.insert(text, name, room, "notification", dt=-600_001)
                    else:
                        self.insert(text, rival, room + " 异群", "notification", dt=-1000)

        def check(allowed):
            found, offset = set(), 0
            while True:
                page = self.read(offset=offset)
                self.assertEqual(page["summary"]["inferred"], len(allowed) * len(names))
                for row in page["items"]:
                    key = row["room"], row["text"]
                    if row["channel"] != "screen" or key not in targets:
                        continue
                    self.assertNotIn(key, found)
                    found.add(key)
                    case, held_out = targets[key]
                    if case in allowed:
                        self.assertEqual((row["state"], row["actor"]), ("inferred", held_out), key)
                        self.assertTrue(row["proof"])
                        if case == "combined":
                            self.assertEqual(set(row["routes"]), set(channels) & allowed)
                        else:
                            self.assertIn(case, row["routes"])
                    else:
                        self.assertEqual((row["state"], row["actor"], row["proof"]), ("unknown", "", []), key)
                offset += len(page["items"])
                if offset == page["total"]:
                    break
                self.assertTrue(page["items"])
            self.assertEqual(found, set(targets))

        primary = {"group_recall_enabled": True, "ocr_capture_all_local_only": True}
        self.config.write_text(json.dumps(primary))
        check(set())
        self.config.write_text(json.dumps(primary | {"notif_capture_all_local_only": True}))
        check({"notification", "combined"})
        self.config.write_text(json.dumps(self.options))
        check({*channels, "combined"})
        self.learn(*links)
        check({*channels, "combined", "avatar"})
        self.store.rebuild_from_l0()
        check({*channels, "combined", "avatar"})
        self.assertEqual(self.read(pending=True)["total"], 36)
        self.assertEqual(self.read(pending=True, include_inferred=False)["total"], 72)
        self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"]), [])
