"""Isolated synthetic tests for manual local-only WeChat archive import.

Uses disposable temporary directories and isolated HubStores only. Never touches
real user data, real apps, desktop state, services, or the network.
"""

from __future__ import annotations

import ast
import datetime
import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

import local_archive as archive
import notification_source as source
from context_hub.models import now_ms
from context_hub.personal_mode import set_mode
from context_hub.store import HubStore, HubStoreError

SCRIPT_PATH = Path(__file__).resolve().with_name("local_archive.py")


def _iso(ts_ms: int) -> str:
    return datetime.datetime.fromtimestamp(ts_ms / 1000, tz=datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _epoch_sec(ts_ms: int) -> int:
    return ts_ms // 1000


class LocalArchiveTestBase(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="rm-wx-local-archive-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.fake_home = self.root / "fake_home"
        self.fake_home.mkdir(mode=0o700)
        self.hub = self.root / "hub"
        self.hub.mkdir(mode=0o700)
        self.archive_dir = self.root / "selected_wechat_exports"
        self.archive_dir.mkdir(mode=0o700)
        self.store = HubStore(self.hub)
        self.addCleanup(self.store.close)
        set_mode(self.hub, True)

        self.plugins_path = self.hub / "plugins" / "plugins_state.json"
        self.plugins_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.plugins_path.write_text(
            json.dumps(
                {
                    "enabled": {source.PLUGIN: True},
                    "privacy_overrides": {source.PLUGIN: "shareable"},
                }
            ),
            encoding="utf-8",
        )

        self.canonical_path = self.hub / "plugin_configs" / f"{source.PLUGIN}.json"
        self.canonical_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.canonical_path.write_text(
            json.dumps(
                {
                    "default_allowed_tier": "shareable",
                    "allow_sessions": ["wxid_room_alpha", "1001@chatroom"],
                    "session_tiers": {"wxid_room_alpha": "shareable", "1001@chatroom": "shareable"},
                    "self_names": ["OwnerAlias"],
                    "watch_dirs": [],
                    "local_archive_dirs": [str(self.archive_dir)],
                }
            ),
            encoding="utf-8",
        )

        self.legacy_path = self.hub / "inbox" / "chat" / "chat_allowlist.json"
        self.now = (now_ms() // 1000) * 1000
        self.ts_120d = self.now - 120 * 86_400_000
        self.ts_200d = self.now - 200 * 86_400_000
        self.ts_400d = self.now - 400 * 86_400_000

    def configure_canonical(self, **updates) -> None:
        current = json.loads(self.canonical_path.read_text(encoding="utf-8"))
        current.update(updates)
        self.canonical_path.write_text(json.dumps(current, ensure_ascii=False), encoding="utf-8")

    def configure_legacy(self, payload: dict) -> None:
        self.legacy_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.legacy_path.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")

    def write_std_wechat_json(
        self,
        relpath: str,
        messages: list[dict],
        *,
        platform: str = "wechat",
        session_id: str = "1001@chatroom",
        session_name: str = "合成测试群",
        chat_type: str = "group",
        members: list[dict] | None = None,
        base_dir: Path | None = None,
    ) -> Path:
        target = (base_dir or self.archive_dir) / relpath
        target.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "meta": {
                "platform": platform,
                "type": chat_type,
                "groupId": session_id,
                "name": session_name,
            },
            "members": members
            if members is not None
            else [
                {"platformId": "u_self", "accountName": "OwnerAlias", "isSelf": True},
                {"platformId": "u_peer", "accountName": "成员甲", "isSelf": False},
                {"platformId": "u_peer2", "accountName": "成员乙", "isSelf": False},
            ],
            "messages": messages,
        }
        target.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
        return target

    def write_jsonl(self, relpath: str, rows: list[dict], *, base_dir: Path | None = None) -> Path:
        target = (base_dir or self.archive_dir) / relpath
        target.parent.mkdir(parents=True, exist_ok=True)
        body = "\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n"
        target.write_text(body, encoding="utf-8")
        return target

    def receipt_dir(self) -> Path:
        return self.hub / "plugin_state" / source.PLUGIN / "local_archive"

    def run_cli(self, *args: str, env_override: dict[str, str] | None = None) -> tuple[int, dict, str, str]:
        cmd = [sys.executable, "-IB", str(SCRIPT_PATH), *args]
        env = {
            "HOME": str(self.fake_home),
            "CONTEXT_HUB_DEVICE_ID": "test-mac",
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "LANG": "C.UTF-8",
            "PYTHONNOUSERSITE": "1",
        }
        if env_override:
            env.update(env_override)
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=20, check=False)
        parsed = json.loads(proc.stdout.strip()) if proc.stdout.strip() else {}
        return proc.returncode, parsed, proc.stdout, proc.stderr


class LocalArchiveBehaviorTests(LocalArchiveTestBase):
    def test_ordinary_archive_rejects_row_specific_platform_and_non_text_conflicts(self):
        self.write_std_wechat_json("one.json", [
            {"type": 1, "serverId": "base", "sender": "test", "timestamp": _epoch_sec(self.ts_120d),
             "content": "完整文字"},
            {"type": 1, "platform": "other", "serverId": "foreign", "sender": "test",
             "timestamp": _epoch_sec(self.ts_120d) + 1, "content": "其他来源"},
            {"type": 34, "sender": "test", "timestamp": _epoch_sec(self.ts_120d) + 2,
             "content": "无编号语音"},
        ])
        archive.apply(self.hub)
        items = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual([item["content"]["text"] for item in items], ["完整文字"])

    def test_concatenated_chatlab_exports_do_not_share_the_last_header(self):
        def header(label, platform="wechat"):
            return {"_type": "header", "meta": {
                "platform": platform, "type": "group", "groupId": label, "name": "合成测试" + label,
            }}

        def line(i, **kw):
            return {"_type": "message", "type": 1, "serverId": f"id{i}", "sender": "样例成员",
                    "timestamp": _epoch_sec(self.ts_120d) + i, "content": f"仅作样例{i}", **kw}

        self.write_jsonl("two-rooms.jsonl", [
            header("111@chatroom"), line(1),
            header("222@chatroom", "other"), line(2),
            header("333@chatroom"), line(3), line(4, platform="other"),
        ])
        archive.apply(self.hub)
        rows = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual({(x["context"]["session_id"], x["content"]["text"]) for x in rows},
                         {("111@chatroom", "仅作样例1"), ("333@chatroom", "仅作样例3")})
        self.assertEqual(archive.apply(self.hub)["created"], 0)
        self.assertEqual(archive.undo(self.hub)["reverted"], 2)

    def test_unconfirmed_import_can_retry_after_index_rebuild(self):
        self.write_jsonl("retry.jsonl", [{
            "platform": "wechat", "serverId": "unique-retry", "createTime": _epoch_sec(self.ts_120d),
            "senderName": "样例成员", "content": "中断后仍能重新导入的普通消息",
            "sessionId": "1220@chatroom", "sessionName": "重试样例",
        }])
        original = HubStore.ingest_event

        def interrupt(store, payload):
            original(store, payload)
            raise OSError("simulated interruption before commit")

        with patch.object(HubStore, "ingest_event", interrupt), self.assertRaises(archive.LocalArchiveError):
            archive.apply(self.hub)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])
        self.assertFalse(any((self.hub / "raw").rglob("wechat.jsonl")))
        self.assertFalse((self.hub / "raw/_tombstones.jsonl").exists())
        self.assertEqual(archive.preview(self.hub)["eligible"], 1)
        self.store.close()
        (self.hub / "hub.sqlite3").unlink()
        rebuilt = HubStore(self.hub)
        self.addCleanup(rebuilt.close)
        rebuilt.rebuild_from_l0()
        self.assertEqual(rebuilt.list_raw(agent=False, sources=["wechat"]), [])
        self.assertEqual(archive.apply(self.hub)["created"], 1)
        self.assertEqual(archive.apply(self.hub)["created"], 0)
        self.assertFalse(rebuilt.list_raw(agent=True, sources=["wechat"]))
        self.assertEqual(archive.undo(self.hub)["reverted"], 1)
        self.assertEqual(archive.preview(self.hub)["eligible"], 0)

    def test_credential_values_not_technical_discussion(self):
        ordinary = [
            "今天刷了 LeetCode 1024 题", "升级到 VSCode 2026 版本",
            "排查 error code 4004 的原因", "邮编 zip code 94107",
            "Unicode 15000 字符集", "请开启 2FA 保护账号", "讨论 MFA 和 SSO 方案",
            "模型配置 max_token: 4096", "prompt_token=1200 延迟很低", "商品 barcode 8901234 已扫描",
        ]
        protected = [
            "Your code is 435712", "字样Code：778812", "2FA 221 999", "MFA: 311026",
            "请用码 887924 登录", "123456 is your access code", "API_token=simulated-value",
            "max_token=123456abc", "pin 4829", "TOTP 是 1324", "Members: 2FA=123456",
            "临时口令 834927", "密码123678", "授权码 035921", "输入密码后再填验证码 222345",
        ]
        self.write_jsonl("values.jsonl", [{
            "platform": "wechat", "serverId": f"entry{i}", "createTime": _epoch_sec(self.ts_120d) + i,
            "senderName": "测试甲", "content": msg, "sessionId": "1001@chatroom", "sessionName": "开发测试",
        } for i, msg in enumerate(ordinary + protected)])
        status = archive.preview(self.hub)
        self.assertEqual(status["eligible"], len(ordinary))
        self.assertEqual(status["protected"], len(protected))
        self.assertEqual(archive.apply(self.hub)["created"], len(ordinary))
        actual = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual({r["content"]["text"] for r in actual}, set(ordinary))
        self.assertFalse(self.store.list_raw(agent=True, sources=["wechat"]))

    def test_module_has_no_network_subprocess_or_logging_imports(self):
        tree = ast.parse(SCRIPT_PATH.read_text(encoding="utf-8"))
        forbidden = {"subprocess", "urllib", "http", "socket", "logging", "requests", "httpx"}
        imported = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    imported.add(alias.name.split(".")[0])
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported.add(node.module.split(".")[0])
        self.assertEqual(imported & forbidden, set())

    def test_empty_valid_archive_dir_succeeds_without_receipt(self):
        prev = archive.preview(self.hub)
        self.assertEqual(prev["status"], "ok")
        self.assertEqual(prev["mode"], "preview")
        self.assertEqual((prev["dirs_configured"], prev["files_scanned"], prev["eligible"]), (1, 0, 0))
        self.assertFalse(self.receipt_dir().exists())

        res = archive.apply(self.hub)
        self.assertEqual(res["status"], "ok")
        self.assertEqual(res["created"], 0)
        self.assertIsNone(res["receipt_id"])
        self.assertFalse(self.receipt_dir().exists())

    def test_older_than_90d_explicit_wechat_formats_strict_private_and_cold_rebuild(self):
        # Add an explicit shareable Hub privacy_rule for source='wechat' to verify it CANNOT widen tier.
        with self.store._tx(True) as db:
            db.execute(
                "INSERT OR REPLACE INTO privacy_rules(id,scope,match_value,default_tier,priority,description,created_at) "
                "VALUES('test-wx-shareable','source','wechat','shareable',1,'test override',1)"
            )

        # 1. Standard JSON (200d ago)
        self.write_std_wechat_json(
            "std_200d.json",
            [
                {
                    "type": 1,
                    "serverId": "srv_std_1",
                    "sender": "u_self",
                    "timestamp": _epoch_sec(self.ts_200d),
                    "content": "标准导出本人两百天前消息",
                },
                {
                    "type": 1,
                    "serverId": "srv_std_2",
                    "sender": "u_peer",
                    "timestamp": _epoch_sec(self.ts_200d + 60_000),
                    "content": "标准导出对方两百天前消息",
                },
            ],
        )

        # 2. Session-envelope JSON with wxid (120d ago)
        (self.archive_dir / "sess_120d.json").write_text(
            json.dumps(
                {
                    "account": {"wxid": "wxid_owner"},
                    "session": {"wxid": "wxid_room_alpha", "displayName": "单聊甲", "isGroup": False},
                    "senders": [
                        {"senderID": 1, "accountId": "wxid_owner", "displayName": "OwnerAccount"},
                        {"senderID": 2, "accountId": "wxid_room_alpha", "displayName": "单聊甲"},
                    ],
                    "messages": [
                        {
                            "serverId": "srv_sess_1",
                            "createTime": _epoch_sec(self.ts_120d),
                            "senderID": 1,
                            "content": "会话信封本人一百二十天前消息",
                        },
                        {
                            "createTime": _epoch_sec(self.ts_120d + 30_000),
                            "senderID": 2,
                            "content": "无服务端编号使用稳定指纹",
                        },
                    ],
                },
                ensure_ascii=False,
            ),
            encoding="utf-8",
        )

        # 3. Generic JSONL with explicit platform='wechat' (400d ago) + self_names alias
        self.write_jsonl(
            "generic_400d.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "srv_jl_1",
                    "createTime": _epoch_sec(self.ts_400d),
                    "senderDisplayName": "OwnerAlias",
                    "content": "四百天前别名归属本人",
                    "sessionId": "wxid_room_beta",
                    "sessionName": "旧项目沟通",
                }
            ],
        )

        # 4. wechat-archive-delta/v1 JSONL (400d ago)
        self.write_jsonl(
            "delta_400d.jsonl",
            [
                {
                    "schema": "wechat-archive-delta/v1",
                    "op": "upsert",
                    "uid": "delta_uid_1",
                    "payload": {
                        "server_id": "srv_delta_1",
                        "create_time": _epoch_sec(self.ts_400d + 120_000),
                        "session_username": "wxid_delta_room",
                        "sender_username": "成员丙",
                        "message_content": "增量归档纯文本消息",
                        "local_type": 1,
                    },
                }
            ],
        )

        # 5. Explicit WeChat CSV + ZIP bundle (including non-wechat inner member that must be skipped)
        (self.archive_dir / "explicit_wx.csv").write_text(
            "platform,serverId,timestamp,sender,content,session_id,session_name\n"
            f"wechat,srv_csv_1,{_iso(self.ts_200d + 180_000)},成员丁,显式微信表格纯文本,wxid_csv_room,表格房间\n",
            encoding="utf-8",
        )
        zip_buf = io.BytesIO()
        with zipfile.ZipFile(zip_buf, "w", compression=zipfile.ZIP_DEFLATED) as zf:
            zf.writestr(
                "exports/inner_wx.jsonl",
                json.dumps(
                    {
                        "platform": "wechat",
                        "serverId": "srv_zip_1",
                        "createTime": _epoch_sec(self.ts_400d + 240_000),
                        "senderName": "成员戊",
                        "content": "压缩包内显式微信纯文本",
                        "sessionId": "wxid_zip_room",
                        "sessionName": "压缩包会话",
                    },
                    ensure_ascii=False,
                )
                + "\n",
            )
            zf.writestr(
                "exports/inner_tg.jsonl",
                json.dumps(
                    {
                        "platform": "telegram",
                        "serverId": "srv_zip_tg",
                        "createTime": _epoch_sec(self.ts_400d + 300_000),
                        "senderName": "TgUser",
                        "content": "must not be imported",
                        "sessionId": "tg_room",
                        "sessionName": "TgRoom",
                    }
                )
                + "\n",
            )
            zf.writestr("__MACOSX/exports/._inner_wx.jsonl", b"metadata")
        (self.archive_dir / "bundle_400d.zip").write_bytes(zip_buf.getvalue())

        # Preview must be strictly read-only and leak zero text/paths/names.
        prev = archive.preview(self.hub)
        self.assertEqual(prev["status"], "ok")
        self.assertEqual(prev["files_scanned"], 6)
        self.assertEqual(prev["eligible"], 8)
        self.assertEqual(prev["non_wechat"], 1)
        prev_json = json.dumps(prev, ensure_ascii=False)
        for sensitive in ("selected_wechat_exports", "std_200d", "合成测试群", "标准导出", "OwnerAlias", "TgRoom"):
            self.assertNotIn(sensitive, prev_json)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])
        self.assertFalse(self.receipt_dir().exists())

        # Apply with plan binding.
        applied = archive.apply(self.hub, plan_id=prev["plan"])
        self.assertEqual(applied["status"], "ok")
        self.assertEqual(applied["created"], 8)
        self.assertEqual(applied["updated"], 0)
        self.assertEqual(applied["ingest"], {"created": 8, "updated": 0, "existing": 0})
        rid = applied["receipt_id"]
        self.assertIsNotNone(rid)
        self.assertRegex(rid, r"^[0-9]{13}_[0-9a-f]{16}$")

        # Verify receipt permissions and zero plaintext leakage.
        rdir = self.receipt_dir()
        rfile = rdir / f"{rid}.json"
        self.assertEqual(stat.S_IMODE(rdir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(rfile.stat().st_mode), 0o600)
        rtext = rfile.read_text(encoding="utf-8")
        for sensitive in ("selected_wechat_exports", "合成测试群", "标准导出", "OwnerAlias"):
            self.assertNotIn(sensitive, rtext)

        # Verify strict privacy invariants BEFORE and AFTER cold L0 rebuild.
        cutoff_90d = self.now - 90 * 86_400_000
        for cold in (False, True):
            if cold:
                self.store.rebuild_from_l0()
            rows = self.store.list_raw(agent=False, sources=["wechat"], limit=100)
            self.assertEqual(len(rows), 8)
            self.assertEqual(self.store.list_raw(agent=True, sources=["wechat"], limit=100), [])
            source_ids = set()
            self_actors = 0
            for row in rows:
                self.assertLess(row["t_start"], cutoff_90d)
                self.assertEqual(row["kind"], "message")
                self.assertEqual(row["privacy"]["tier"], "local_only")
                self.assertTrue(row["privacy"]["locked"])
                self.assertTrue(row["privacy"]["device_bound"])
                self.assertEqual(row["provenance"]["connector"], archive.CONNECTOR)
                self.assertEqual(row["context"]["capture_mode"], archive.MODE)
                self.assertNotIn("import_filename", row["context"])
                source_ids.add(row["provenance"]["source_id"])
                if row["actor"] == "self":
                    self_actors += 1
                with self.assertRaises(HubStoreError):
                    self.store.get_raw(row["id"], agent=True)
            self.assertEqual(self_actors, 3)
            self.assertIn("wechat:1001@chatroom:srv_std_1", source_ids)
            self.assertIn("wechat:wxid_room_alpha:srv_sess_1", source_ids)
            self.assertIn("wechat:wxid_room_beta:srv_jl_1", source_ids)
            self.assertIn("wechat:wxid_delta_room:srv_delta_1", source_ids)
            self.assertIn("wechat:wxid_csv_room:srv_csv_1", source_ids)
            self.assertIn("wechat:wxid_zip_room:srv_zip_1", source_ids)
            self.assertTrue(any(s.startswith("wechat:wxid_room_alpha:fp:") for s in source_ids))

        # Re-run must be idempotent: 0 eligible, 8 existing, 0 created, no new receipt.
        prev2 = archive.preview(self.hub)
        self.assertEqual((prev2["eligible"], prev2["existing"]), (0, 8))
        applied2 = archive.apply(self.hub)
        self.assertEqual((applied2["created"], applied2["existing"], applied2["receipt_id"]), (0, 8, None))
        self.assertEqual(len(list(rdir.iterdir())), 1)

    def test_restricts_to_explicit_wechat_plain_text_only(self):
        # Non-WeChat or unspecified platform exports -> ALL skipped as non_wechat.
        self.write_std_wechat_json(
            "tg_std.json",
            [{"type": 1, "serverId": "t1", "sender": "u_peer", "timestamp": _epoch_sec(self.ts_120d), "content": "tg"}],
            platform="telegram",
        )
        self.write_jsonl(
            "tg_generic.jsonl",
            [
                {
                    "platform": "telegram",
                    "serverId": "t2",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "Bob",
                    "content": "tg jsonl",
                    "sessionId": "r1",
                    "sessionName": "R1",
                },
                {
                    "serverId": "u1",
                    "createTime": _epoch_sec(self.ts_120d + 1000),
                    "senderName": "Bob",
                    "content": "unspecified jsonl",
                    "sessionId": "r1",
                    "sessionName": "R1",
                },
            ],
        )
        (self.archive_dir / "tg_and_unspec.csv").write_text(
            "platform,serverId,timestamp,sender,content,session_id,session_name\n"
            f"telegram,c1,{_iso(self.ts_120d)},Alice,tg csv,r2,R2\n"
            f",c2,{_iso(self.ts_120d + 1000)},Alice,unspec csv,r2,R2\n",
            encoding="utf-8",
        )
        (self.archive_dir / "unspec_sess.json").write_text(
            json.dumps(
                {
                    "session": {"id": "plain_room", "displayName": "PlainRoom"},
                    "messages": [
                        {"serverId": "u2", "createTime": _epoch_sec(self.ts_120d), "senderName": "Bob", "content": "hi"}
                    ],
                }
            ),
            encoding="utf-8",
        )
        (self.archive_dir / "pasted_chat.txt").write_text(
            "群聊「粘贴群」的聊天记录\nAlice 2025-01-01 10:00\nhello\nBob 2025-01-01 10:01\nworld\n",
            encoding="utf-8",
        )
        self.write_jsonl(
            "generic_delta.jsonl",
            [
                {
                    "schema": "chat-archive-delta/v1",
                    "op": "upsert",
                    "uid": "cd1",
                    "payload": {
                        "server_id": "cd_s1",
                        "create_time": _epoch_sec(self.ts_120d),
                        "session_username": "room_x",
                        "sender_username": "Bob",
                        "message_content": "neutral delta",
                        "local_type": 1,
                    },
                }
            ],
        )

        # Explicit WeChat export with non-plain-text payloads, placeholders, system chats, plus 2 ordinary texts.
        self.write_jsonl(
            "mixed_wx.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "nt_link",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "type": "link",
                    "linkCard": {"title": "文章标题", "url": "https://example.test/a"},
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_xml_card",
                    "createTime": _epoch_sec(self.ts_120d + 1000),
                    "senderName": "成员甲",
                    "content": "<msg><appmsg><type>5</type><title>卡片</title><url>https://example.test/b</url></appmsg></msg>",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_file",
                    "createTime": _epoch_sec(self.ts_120d + 2000),
                    "senderName": "成员甲",
                    "fileName": "report.pdf",
                    "content": "[文件]",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_voice",
                    "createTime": _epoch_sec(self.ts_120d + 3000),
                    "senderName": "成员甲",
                    "transcript": "一段语音转写",
                    "content": "[语音]",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_loc",
                    "createTime": _epoch_sec(self.ts_120d + 4000),
                    "senderName": "成员甲",
                    "locationPoiname": "模拟大厦",
                    "content": "[位置]",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_draft",
                    "createTime": _epoch_sec(self.ts_120d + 5000),
                    "senderName": "成员甲",
                    "content": "[草稿]未发送内容",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "nt_sys",
                    "createTime": _epoch_sec(self.ts_120d + 6000),
                    "senderName": "系统",
                    "content": "账单提醒",
                    "sessionId": "wxid_sys",
                    "sessionName": "服务通知",
                },
                {
                    "platform": "wechat",
                    "serverId": "ok_plain_1",
                    "createTime": _epoch_sec(self.ts_120d + 7000),
                    "senderName": "成员甲",
                    "content": "普通消息包含代码标签 <msg> 和文档链接 https://example.test/docs",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "ok_plain_2",
                    "createTime": _epoch_sec(self.ts_120d + 8000),
                    "senderName": "成员甲",
                    "content": "带连接符表情 👨‍👩‍👧‍👦 保持原样",
                    "sessionId": "wxid_m1",
                    "sessionName": "普通会话",
                },
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual(prev["eligible"], 2)
        self.assertGreaterEqual(prev["non_wechat"], 7)
        self.assertGreaterEqual(prev["non_text"], 5)
        self.assertEqual(prev["placeholder"], 1)
        self.assertEqual(prev["system"], 1)

        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 2)
        texts = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(
            texts,
            {
                "普通消息包含代码标签 <msg> 和文档链接 https://example.test/docs",
                "带连接符表情 👨‍👩‍👧‍👦 保持原样",
            },
        )

    def test_skips_credentials_and_secrets_without_modifying_ordinary_messages(self):
        fake_key = "sk-ant-api03-" + "A" * 28
        fake_cf_key = "sk-proj-\u200b" + "B" * 28
        fake_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c"
        rows = [
            ("c_api", f"我的密钥 {fake_key}"),
            ("c_cf", f"隐藏字符密钥 {fake_cf_key}"),
            ("c_jwt", f"Bearer {fake_jwt}"),
            ("c_otp", "登录验证码 649201，5分钟有效"),
            ("c_bare", "482910"),
            ("c_pwd", "password: Abc123456789!"),
            ("c_url_auth", "https://user:secretpass@internal.example.test/api"),
            ("c_url_tok", "https://example.test/callback?access_token=abcdef123456"),
            ("c_pem", "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEF\n-----END PRIVATE KEY-----"),
            ("ok_1", "下周二下午三点评审架构方案，邮箱联系 ops@example.test"),
        ]
        self.write_jsonl(
            "creds.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": sid,
                    "createTime": _epoch_sec(self.ts_120d + idx * 1000),
                    "senderName": "成员甲",
                    "content": text,
                    "sessionId": "wxid_sec",
                    "sessionName": "研发组",
                }
                for idx, (sid, text) in enumerate(rows)
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual((prev["protected"], prev["eligible"]), (9, 1))
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 1)
        stored = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual(len(stored), 1)
        self.assertEqual(stored[0]["content"]["text"], "下周二下午三点评审架构方案，邮箱联系 ops@example.test")

    def test_exclusions_ambient_legacy_aliases_middle_dot_and_redactions(self):
        self.configure_canonical(
            exclude_sessions=["skip_mid"],
            ambient_exclude_titles=["项目·讨论", "A-B"],
            session_aliases={
                "wxid_via_alias": "skip_mid",
                "skip_mid": "wxid_final_target",
            },
            session_tiers={"wxid_redacted_canon": "redacted"},
        )
        self.configure_legacy(
            {
                "exclude_sessions": ["wxid_legacy_excl"],
                "ambient_exclude_titles": ["旧版排除房间"],
                "session_tiers": {"wxid_redacted_legacy": "redacted"},
            }
        )
        self.write_jsonl(
            "exclusions.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "e1",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "甲",
                    "content": "skip alias hop",
                    "sessionId": "wxid_via_alias",
                    "sessionName": "别名会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "e2",
                    "createTime": _epoch_sec(self.ts_120d + 1000),
                    "senderName": "甲",
                    "content": "skip confusable dot",
                    "sessionId": "wxid_dot",
                    "sessionName": "项目•讨论 (12)",
                },
                {
                    "platform": "wechat",
                    "serverId": "e3",
                    "createTime": _epoch_sec(self.ts_120d + 2000),
                    "senderName": "甲",
                    "content": "skip legacy sid",
                    "sessionId": "wxid_legacy_excl",
                    "sessionName": "正常名字",
                },
                {
                    "platform": "wechat",
                    "serverId": "e4",
                    "createTime": _epoch_sec(self.ts_120d + 3000),
                    "senderName": "甲",
                    "content": "skip legacy ambient",
                    "sessionId": "wxid_leg_amb",
                    "sessionName": "旧版排除房间",
                },
                {
                    "platform": "wechat",
                    "serverId": "r1",
                    "createTime": _epoch_sec(self.ts_120d + 4000),
                    "senderName": "甲",
                    "content": "redacted canon",
                    "sessionId": "wxid_redacted_canon",
                    "sessionName": "脱敏房间甲",
                },
                {
                    "platform": "wechat",
                    "serverId": "r2",
                    "createTime": _epoch_sec(self.ts_120d + 5000),
                    "senderName": "甲",
                    "content": "redacted legacy",
                    "sessionId": "wxid_redacted_legacy",
                    "sessionName": "脱敏房间乙",
                },
                {
                    "platform": "wechat",
                    "serverId": "ok_ab",
                    "createTime": _epoch_sec(self.ts_120d + 6000),
                    "senderName": "甲",
                    "content": "连字符排除不误伤普通词",
                    "sessionId": "wxid_ab",
                    "sessionName": "AB",
                },
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual((prev["excluded"], prev["redacted"], prev["eligible"]), (4, 2, 1))
        self.assertEqual(archive.apply(self.hub)["created"], 1)

    def test_recalls_withdrawals_and_redacted_prior_rows_suppressed_after_rebuild(self):
        # Pre-existing deleted Hub chat record + deleted OCR record + redacted OCR record + existing recall notice.
        deleted_chat = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "actor": "成员甲",
                "t_start": self.ts_120d,
                "context": {"session_id": "wxid_hist", "session_name": "历史会话"},
                "content": {"text": "已删除的旧归档消息"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_hist:srv_deleted"},
            }
        )["event"]["id"]
        self.store.delete_raw(deleted_chat)

        deleted_ocr = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "actor": "成员甲",
                "t_start": self.ts_120d + 10_000,
                "context": {
                    "session_id": source.sid("历史会话"),
                    "session_name": "历史会话",
                    "bubble_side": "peer",
                },
                "content": {"text": "已删除的OCR跨通道消息"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": "ocr-del-1"},
            }
        )["event"]["id"]
        self.store.delete_raw(deleted_ocr)

        redacted_ocr = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "actor": "成员甲",
                "t_start": self.ts_120d + 20_000,
                "context": {
                    "session_id": source.sid("历史会话"),
                    "session_name": "历史会话",
                    "bubble_side": "peer",
                },
                "content": {"text": "[redacted]"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": "ocr-red-1"},
            }
        )["event"]["id"]
        self.store.update_raw_privacy(redacted_ocr, "redacted")

        # Existing recall record in Hub targeting srv_hub_recalled
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message_recall",
                "actor": "system",
                "t_start": self.ts_120d + 31_000,
                "context": {
                    "platform": "wechat",
                    "session_id": "wxid_hist",
                    "session_name": "历史会话",
                    "recalled": True,
                    "recalled_source_id": "srv_hub_recalled",
                },
                "content": {"title": "Message withdrawn", "text": "[Message withdrawn]"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
                "provenance": {
                    "connector": archive.CONNECTOR,
                    "source_id": "wechat:wxid_hist:withdrawn:srv_hub_recalled",
                },
            }
        )

        self.store.rebuild_from_l0()

        self.write_jsonl(
            "recalls_and_withdrawals.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "srv_deleted",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "已删除的旧归档消息",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_ocr_deleted",
                    "createTime": _epoch_sec(self.ts_120d + 10_000),
                    "senderName": "成员甲",
                    "content": "已删除的OCR跨通道消息",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_ocr_redacted",
                    "createTime": _epoch_sec(self.ts_120d + 20_000),
                    "senderName": "成员甲",
                    "content": "未脱敏原文不能恢复",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_hub_recalled",
                    "createTime": _epoch_sec(self.ts_120d + 30_000),
                    "senderName": "成员甲",
                    "content": "已被Hub撤回记录标记的消息",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_batch_recalled",
                    "createTime": _epoch_sec(self.ts_120d + 40_000),
                    "senderName": "成员甲",
                    "content": "本批稍后被撤回的消息",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_batch_recall_notice",
                    "createTime": _epoch_sec(self.ts_120d + 41_000),
                    "senderName": "系统",
                    "content": "<sysmsg type='revokemsg'><revokemsg><newmsgid>srv_batch_recalled</newmsgid><replacemsg>撤回了一条消息</replacemsg></revokemsg></sysmsg>",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_plain_recall",
                    "createTime": _epoch_sec(self.ts_120d + 50_000),
                    "senderName": "系统",
                    "content": "You recalled a message",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_survives",
                    "createTime": _epoch_sec(self.ts_120d + 60_000),
                    "senderName": "成员甲",
                    "content": "未撤回未删除的普通消息",
                    "sessionId": "wxid_hist",
                    "sessionName": "历史会话",
                },
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual(prev["withdrawn"], 2)
        self.assertEqual(prev["redacted"], 1)
        self.assertEqual(prev["recalled"], 4)  # hub_recalled + batch_recalled + xml recall notice + plain recall notice
        self.assertEqual(prev["eligible"], 1)
        self.assertEqual(archive.apply(self.hub)["created"], 1)
        active = [
            r for r in self.store.list_raw(agent=False, sources=["wechat"]) if r["kind"] == "message"
        ]
        self.assertEqual([r["content"]["text"] for r in active], ["未撤回未删除的普通消息"])

    def test_cross_channel_exact_dedup_when_proven_and_keeps_unproven(self):
        # 1. Proven OCR match in group (same room, same sender, exact text, +2s)
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "actor": "成员甲",
                "t_start": self.ts_120d + 2_000,
                "context": {
                    "session_id": source.sid("跨通道群"),
                    "session_name": "跨通道群",
                    "is_group": True,
                    "bubble_side": "peer",
                },
                "content": {"text": "收到方案"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": "ocr-group-1"},
            }
        )
        # 2. Proven notification match in 1:1 DM (+1.5s)
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "actor": "单聊乙",
                "t_start": self.ts_120d + 101_500,
                "context": {
                    "session_id": source.sid("单聊乙"),
                    "session_name": "单聊乙",
                    "is_group": False,
                },
                "content": {"text": "明天见"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-notification", "source_id": "notif-dm-1"},
            }
        )
        # 3. Self OCR message (+1s) must NOT suppress peer echo with same text!
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "actor": "self",
                "t_start": self.ts_120d + 201_000,
                "context": {
                    "session_id": source.sid("单聊乙"),
                    "session_name": "单聊乙",
                    "is_group": False,
                    "bubble_side": "self",
                },
                "content": {"text": "好的"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": "ocr-self-1"},
            }
        )

        self.write_std_wechat_json(
            "group_cc.json",
            [
                # Matches OCR exact -> skip
                {
                    "type": 1,
                    "serverId": "cc_dup",
                    "sender": "u_peer",
                    "timestamp": _epoch_sec(self.ts_120d),
                    "content": "收到方案",
                },
                # Different group member saying same text 1s later -> KEEP!
                {
                    "type": 1,
                    "serverId": "cc_other_sender",
                    "sender": "u_peer2",
                    "timestamp": _epoch_sec(self.ts_120d + 1_000),
                    "content": "收到方案",
                },
                # Same member saying same text 60s later -> KEEP!
                {
                    "type": 1,
                    "serverId": "cc_later",
                    "sender": "u_peer",
                    "timestamp": _epoch_sec(self.ts_120d + 60_000),
                    "content": "收到方案",
                },
            ],
            session_id="2002@chatroom",
            session_name="跨通道群",
            chat_type="group",
        )
        self.write_jsonl(
            "dm_cc.jsonl",
            [
                # Matches DM notification -> skip
                {
                    "platform": "wechat",
                    "serverId": "dm_dup",
                    "createTime": _epoch_sec(self.ts_120d + 100_000),
                    "senderName": "单聊乙",
                    "content": "明天见",
                    "sessionId": "wxid_dm_b",
                    "sessionName": "单聊乙",
                },
                # Peer echoing self's "好的" -> KEEP!
                {
                    "platform": "wechat",
                    "serverId": "dm_peer_echo",
                    "createTime": _epoch_sec(self.ts_120d + 200_000),
                    "senderName": "单聊乙",
                    "content": "好的",
                    "sessionId": "wxid_dm_b",
                    "sessionName": "单聊乙",
                },
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual((prev["cross_channel_existing"], prev["eligible"]), (2, 3))
        self.assertEqual(archive.apply(self.hub)["created"], 3)

    def test_never_revises_prior_shareable_rows_and_skips_conflicts_and_ambiguous(self):
        # Prior shareable Hub chat import row
        prior_res = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "actor": "成员甲",
                "t_start": self.ts_120d,
                "context": {"platform": "wechat", "session_id": "wxid_prior", "session_name": "旧分享群"},
                "content": {"title": "旧分享群 · 成员甲", "text": "原有可共享消息"},
                "privacy": {"tier": "shareable", "device_bound": True, "locked": False},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_prior:srv_same"},
            }
        )
        prior_id = prior_res["event"]["id"]

        # Prior row whose source_id will be conflicted by different text
        conflict_res = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "actor": "成员甲",
                "t_start": self.ts_120d + 10_000,
                "context": {"platform": "wechat", "session_id": "wxid_prior", "session_name": "旧分享群"},
                "content": {"title": "旧分享群 · 成员甲", "text": "原始正文"},
                "privacy": {"tier": "shareable", "device_bound": True, "locked": False},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_prior:srv_conflict"},
            }
        )
        conflict_id = conflict_res["event"]["id"]

        # Cyclic alias for ambiguous session test
        self.configure_canonical(session_aliases={"wxid_cycle_a": "wxid_cycle_b", "wxid_cycle_b": "wxid_cycle_a"})

        self.write_jsonl(
            "part1.jsonl",
            [
                # Exact existing -> skip, never revise or downgrade/upgrade prior row
                {
                    "platform": "wechat",
                    "serverId": "srv_same",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "原有可共享消息",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                # Conflicting text for existing source_id -> conflict, never revise!
                {
                    "platform": "wechat",
                    "serverId": "srv_conflict",
                    "createTime": _epoch_sec(self.ts_120d + 10_000),
                    "senderName": "成员甲",
                    "content": "被篡改的新正文",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                # In-batch duplicate (identical) -> dedup cleanly to 1
                {
                    "platform": "wechat",
                    "serverId": "srv_dup_ok",
                    "createTime": _epoch_sec(self.ts_120d + 20_000),
                    "senderName": "成员甲",
                    "content": "两份文件一致的记录",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                # In-batch conflict (same ID, A + A + B) -> ALL 3 counted as conflict, 0 duplicate_in_batch!
                {
                    "platform": "wechat",
                    "serverId": "srv_batch_conflict",
                    "createTime": _epoch_sec(self.ts_120d + 30_000),
                    "senderName": "成员甲",
                    "content": "版本A",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_batch_conflict",
                    "createTime": _epoch_sec(self.ts_120d + 30_000),
                    "senderName": "成员甲",
                    "content": "版本A",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                # Cyclic alias -> ambiguous!
                {
                    "platform": "wechat",
                    "serverId": "srv_cycle",
                    "createTime": _epoch_sec(self.ts_120d + 40_000),
                    "senderName": "成员甲",
                    "content": "循环别名消息",
                    "sessionId": "wxid_cycle_a",
                    "sessionName": "循环群",
                },
            ],
        )
        self.write_jsonl(
            "part2.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "srv_dup_ok",
                    "createTime": _epoch_sec(self.ts_120d + 20_000),
                    "senderName": "成员甲",
                    "content": "两份文件一致的记录",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_batch_conflict",
                    "createTime": _epoch_sec(self.ts_120d + 30_000),
                    "senderName": "成员甲",
                    "content": "版本B",
                    "sessionId": "wxid_prior",
                    "sessionName": "旧分享群",
                },
            ],
        )

        prev = archive.preview(self.hub)
        self.assertEqual(prev["existing"], 1)
        self.assertEqual(prev["duplicate_in_batch"], 1)
        self.assertEqual(prev["conflict"], 4)  # 1 against DB + 3 conflicting (A, A, B) in-batch
        self.assertEqual(prev["ambiguous"], 1)
        self.assertEqual(prev["eligible"], 1)

        applied = archive.apply(self.hub)
        self.assertEqual((applied["created"], applied["updated"]), (1, 0))

        # Verify both prior rows are completely untouched (revision=1, tier='shareable', original text).
        with self.store._tx(False) as db:
            r1 = db.execute("SELECT revision, privacy_tier, body_text FROM raw_events WHERE id=?", (prior_id,)).fetchone()
            r2 = db.execute("SELECT revision, privacy_tier, body_text FROM raw_events WHERE id=?", (conflict_id,)).fetchone()
        self.assertEqual((r1["revision"], r1["privacy_tier"], r1["body_text"]), (1, "shareable", "原有可共享消息"))
        self.assertEqual((r2["revision"], r2["privacy_tier"], r2["body_text"]), (1, "shareable", "原始正文"))

    def test_controls_personal_mode_plugin_disabled_and_historical_pauses(self):
        t0 = self.ts_120d
        self.write_jsonl(
            "paused.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": f"p_{idx}",
                    "createTime": _epoch_sec(t0 + idx * 1000),
                    "senderName": "成员甲",
                    "content": f"消息{idx}",
                    "sessionId": "wxid_p",
                    "sessionName": "暂停测试",
                }
                for idx in range(3)
            ],
        )

        # Historical pause windows across privacy_pause_history.json and privacy_pause.json (half-open [a, b)).
        (self.hub / "privacy_pause_history.json").write_text(
            json.dumps({"paused_until_ms": 0, "intervals": [[t0, t0 + 1000]]}), encoding="utf-8"
        )
        (self.hub / "privacy_pause.json").write_text(
            json.dumps(
                {"paused_until_ms": 0, "intervals": [[t0 + 1000, t0 + 2000]], "archived_intervals": True}
            ),
            encoding="utf-8",
        )
        prev = archive.preview(self.hub)
        self.assertEqual((prev["paused"], prev["eligible"]), (2, 1))

        # Active pause fails closed before scanning.
        (self.hub / "privacy_pause.json").write_text(
            json.dumps({"paused_until_ms": now_ms() + 600_000, "intervals": [[t0, now_ms() + 600_000]]}),
            encoding="utf-8",
        )
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        (self.hub / "privacy_pause.json").unlink()
        (self.hub / "privacy_pause_history.json").unlink()

        # Personal mode off -> fails closed.
        set_mode(self.hub, False)
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        set_mode(self.hub, True)

        # Plugin disabled -> fails closed.
        self.plugins_path.write_text(json.dumps({"enabled": {source.PLUGIN: False}}), encoding="utf-8")
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        # Invalid privacy override -> fails closed.
        self.plugins_path.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "privacy_overrides": {source.PLUGIN: "paused"}}),
            encoding="utf-8",
        )
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        # Daemon stopped (daemon_desired=False) still allows manual import when plugin is enabled!
        self.plugins_path.write_text(
            json.dumps({"enabled": {source.PLUGIN: True}, "daemon_desired": {source.PLUGIN: False}}),
            encoding="utf-8",
        )
        self.assertEqual(archive.preview(self.hub)["eligible"], 3)

        # Missing canonical config fails closed even if legacy chat_allowlist.json exists.
        canon_backup = self.canonical_path.read_bytes()
        self.canonical_path.unlink()
        self.configure_legacy({"local_archive_dirs": [str(self.archive_dir)]})
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        self.legacy_path.unlink()
        self.canonical_path.write_bytes(canon_backup)

        # Duplicate JSON keys or malformed canonical/plugin_state/legacy files fail closed.
        self.canonical_path.write_text('{"local_archive_dirs": [], "local_archive_dirs": []}', encoding="utf-8")
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        self.canonical_path.write_bytes(canon_backup)

        # Hardlinked privacy_pause.json -> fails closed.
        pause_file = self.hub / "privacy_pause.json"
        pause_file.write_text(json.dumps({"paused_until_ms": 0, "intervals": []}), encoding="utf-8")
        os.link(pause_file, self.root / "pause_hardlink")
        with self.assertRaises(ValueError):
            archive.preview(self.hub)

    def test_path_safety_overlaps_broad_roots_symlinks_hardlinks_placeholders_and_bounds(self):
        # 1. Invalid local_archive_dirs configs all fail closed.
        other_dir = self.root / "other_archive"
        other_dir.mkdir(mode=0o700)
        nested_dir = self.archive_dir / "nested"
        nested_dir.mkdir(mode=0o700)
        symlink_dir = self.root / "symlink_archive"
        symlink_dir.symlink_to(other_dir)
        regular_file = self.root / "not_a_dir.json"
        regular_file.write_text("{}", encoding="utf-8")
        missing_dir = self.root / "missing_secret_marker_dir"

        invalid_configs = [
            {"local_archive_dirs": []},
            {"local_archive_dirs": str(self.archive_dir)},
            {"local_archive_dirs": ["relative/path"]},
            {"local_archive_dirs": ["~/Downloads/WeFlowExports"]},
            {"local_archive_dirs": [str(self.archive_dir) + "/../other_archive"]},
            {"local_archive_dirs": [str(missing_dir)]},
            {"local_archive_dirs": [str(symlink_dir)]},
            {"local_archive_dirs": [str(regular_file)]},
            {"local_archive_dirs": [str(self.archive_dir), str(self.archive_dir)]},
            {"local_archive_dirs": [str(self.archive_dir), str(nested_dir)]},
            {"local_archive_dirs": [str(self.hub)]},
            {"local_archive_dirs": [str(self.hub / "inbox" / "chat")]},
            {"local_archive_dirs": ["/"]},
            {"local_archive_dirs": ["/Users"]},
            {"local_archive_dirs": ["/private/tmp"]},
            {"local_archive_dirs": ["/private/var/folders"]},
            {"local_archive_dirs": [str(Path.home().resolve())]},
            {"local_archive_dirs": [str((Path.home() / "Library").resolve())]},
        ]
        for bad in invalid_configs:
            with self.subTest(bad=bad):
                self.configure_canonical(**bad)
                with self.assertRaises(ValueError):
                    archive.preview(self.hub)

        # Overlap with canonical or legacy watch_dirs fails closed (including parent/child).
        self.configure_canonical(local_archive_dirs=[str(self.archive_dir)], watch_dirs=[str(self.archive_dir)])
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        self.configure_canonical(local_archive_dirs=[str(nested_dir)], watch_dirs=[str(self.archive_dir)])
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        self.configure_canonical(local_archive_dirs=[str(self.archive_dir)], watch_dirs=[])
        self.configure_legacy({"watch_dirs": [str(nested_dir)]})
        with self.assertRaises(ValueError):
            archive.preview(self.hub)
        self.legacy_path.unlink()

        # Restore clean canonical config and test inside-dir unsafe files & unrelated folders.
        self.configure_canonical(local_archive_dirs=[str(self.archive_dir)], watch_dirs=[])
        self.write_jsonl(
            "safe.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "safe_1",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "安全文件里的消息",
                    "sessionId": "wxid_safe",
                    "sessionName": "安全组",
                }
            ],
        )
        # Symlinked export file -> skipped, never read
        outside = self.root / "outside_secret.jsonl"
        outside.write_text(
            json.dumps(
                {
                    "platform": "wechat",
                    "serverId": "evil_sym",
                    "createTime": _epoch_sec(self.ts_120d + 1000),
                    "senderName": "成员甲",
                    "content": "符号链接不应读取",
                    "sessionId": "wxid_safe",
                    "sessionName": "安全组",
                },
                ensure_ascii=False,
            )
            + "\n",
            encoding="utf-8",
        )
        (self.archive_dir / "linked.jsonl").symlink_to(outside)

        # Hardlinked export file -> skipped, never read
        hl_target = self.root / "hardlink_src.jsonl"
        hl_target.write_text(outside.read_text(encoding="utf-8").replace("evil_sym", "evil_hl"), encoding="utf-8")
        os.link(hl_target, self.archive_dir / "hardlinked.jsonl")

        # Cloud placeholder (.icloud) -> skipped, never read
        (self.archive_dir / "stub.jsonl.icloud").write_text("placeholder", encoding="utf-8")

        # Unrelated directories (.git, images, node_modules, Fake.app) and deep nesting (> MAX_SCAN_DEPTH) -> never traversed!
        for skip_rel in (
            ".git/hidden.jsonl",
            "images/photo.jsonl",
            "node_modules/pkg/chat.jsonl",
            "Fake.app/Contents/chat.jsonl",
            "d1/d2/d3/too_deep.jsonl",
        ):
            self.write_jsonl(
                skip_rel,
                [
                    {
                        "platform": "wechat",
                        "serverId": "should_not_scan_" + skip_rel.replace("/", "_"),
                        "createTime": _epoch_sec(self.ts_120d + 2000),
                        "senderName": "成员甲",
                        "content": "不应递归扫描",
                        "sessionId": "wxid_safe",
                        "sessionName": "安全组",
                    }
                ],
            )

        prev = archive.preview(self.hub)
        self.assertEqual(prev["status"], "degraded")
        self.assertEqual(prev["files_scanned"], 1)
        self.assertEqual(prev["skipped_unsafe_files"], 3)
        self.assertGreaterEqual(prev["skipped_dirs"], 5)
        self.assertEqual(prev["eligible"], 1)
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 1)

    def test_stale_plan_mid_batch_change_and_protected_scoped_undo(self):
        data_file = self.write_jsonl(
            "batch.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": f"u_{i}",
                    "createTime": _epoch_sec(self.ts_120d + i * 10_000),
                    "senderName": "成员甲",
                    "content": f"可撤销消息{i}",
                    "sessionId": "wxid_undo",
                    "sessionName": "撤回测试组",
                }
                for i in range(4)
            ],
        )

        # Stale plan after file mutation fails before creating any receipt.
        stale_plan = archive.preview(self.hub)["plan"]
        st = data_file.stat()
        os.utime(data_file, ns=(st.st_atime_ns, st.st_mtime_ns + 5_000_000))
        with self.assertRaises(ValueError):
            archive.apply(self.hub, plan_id=stale_plan)
        self.assertFalse(self.receipt_dir().exists())

        # Mid-batch pause after first insertion aborts remaining writes; partial batch is still undoable while paused!
        original_ingest = HubStore.ingest_event
        calls = 0

        def pause_after_first(store, *args, **kwargs):
            nonlocal calls
            calls += 1
            res = original_ingest(store, *args, **kwargs)
            if calls == 1:
                (self.hub / "privacy_pause.json").write_text(
                    json.dumps(
                        {
                            "paused_until_ms": now_ms() + 600_000,
                            "intervals": [[self.now - 1000, now_ms() + 600_000]],
                        }
                    ),
                    encoding="utf-8",
                )
            return res

        with patch.object(HubStore, "ingest_event", pause_after_first), self.assertRaises(ValueError):
            archive.apply(self.hub)
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)
        pu = archive.preview_undo(self.hub)
        self.assertEqual((pu["reversible"], pu["preserved"]), (1, 0))
        undone = archive.undo(self.hub)
        self.assertEqual((undone["reverted"], undone["preserved"]), (1, 0))
        # Idempotent repeat undo does nothing.
        self.assertEqual(archive.undo(self.hub)["reverted"], 0)
        # Undone item stays withdrawn even after removing pause and rebuilding from L0!
        (self.hub / "privacy_pause.json").unlink()
        self.store.rebuild_from_l0()

        # Remaining 3 items import cleanly into a second batch receipt.
        res2 = archive.apply(self.hub)
        self.assertEqual((res2["withdrawn"], res2["created"]), (1, 3))
        rid2 = res2["receipt_id"]
        rows = sorted(self.store.list_raw(agent=False, sources=["wechat"]), key=lambda r: r["t_start"])
        self.assertEqual(len(rows), 3)

        # Row 0: owner promotes privacy to shareable -> preserved on undo.
        self.store.update_raw_privacy(rows[0]["id"], "shareable")
        # Row 1: Hub infers a project (revision 2, project_inferred=True) -> still reversible on undo!
        with self.store._tx(True) as db:
            self.store._promote_episode_project(
                db, rows[1]["episode_id"], "demo-proj", now_ms(), only_raw_id=rows[1]["id"]
            )
            # Row 2: cited by a decision -> preserved on undo!
            db.execute(
                "INSERT INTO decisions(id,project,topic,statement,status,authority,confidence,valid_at,privacy_tier,created_at,updated_at) "
                "VALUES('dec_test','demo','topic','stmt','active','user',0.9,1,'local_only',1,1)"
            )
            db.execute(
                "INSERT INTO decision_evidence(decision_id,raw_id) VALUES('dec_test',?)",
                (rows[2]["id"],),
            )

        pu2 = archive.preview_undo(self.hub, receipt_id=rid2)
        self.assertEqual((pu2["reversible"], pu2["preserved"]), (1, 2))
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 3)

        u2 = archive.undo(self.hub, receipt_id=rid2)
        self.assertEqual((u2["reverted"], u2["preserved"]), (1, 2))
        remaining_ids = {r["id"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(remaining_ids, {rows[0]["id"], rows[2]["id"]})

        # Bad/traversal receipt IDs and group-readable tampered receipts fail closed.
        with self.assertRaises(ValueError):
            archive.undo(self.hub, receipt_id="../escape")
        bad_rcpt = self.receipt_dir() / f"{rid2}.json"
        os.chmod(bad_rcpt, 0o644)
        with self.assertRaises(ValueError):
            archive.preview_undo(self.hub, receipt_id=rid2)

    def test_cli_preview_apply_undo_and_zero_leakage(self):
        secret_dir = self.root / "PrivateFolderMarker99"
        secret_dir.mkdir(mode=0o700)
        self.configure_canonical(local_archive_dirs=[str(secret_dir)])
        self.write_jsonl(
            "PrivateFileMarker99.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "cli_1",
                    "createTime": _epoch_sec(self.ts_200d),
                    "senderName": "PrivateSenderMarker99",
                    "content": "PrivateBodyMarker99 普通消息",
                    "sessionId": "wxid_cli_secret",
                    "sessionName": "PrivateSessionMarker99",
                }
            ],
            base_dir=secret_dir,
        )

        markers = (
            "PrivateFolderMarker99",
            "PrivateFileMarker99",
            "PrivateSenderMarker99",
            "PrivateBodyMarker99",
            "PrivateSessionMarker99",
            "wxid_cli_secret",
        )

        # 1. Default preview
        rc, out, raw_out, err = self.run_cli("--data-dir", str(self.hub))
        self.assertEqual((rc, err, out["status"], out["mode"], out["eligible"]), (0, "", "ok", "preview", 1))
        for m in markers:
            self.assertNotIn(m, raw_out + err)

        # 2. --apply
        rc2, out2, raw_out2, err2 = self.run_cli("--data-dir", str(self.hub), "--apply")
        self.assertEqual((rc2, err2, out2["status"], out2["mode"], out2["created"]), (0, "", "ok", "apply", 1))
        rid = out2["receipt_id"]
        for m in markers:
            self.assertNotIn(m, raw_out2 + err2)

        # 3. --preview-undo & --undo
        rc3, out3, raw_out3, err3 = self.run_cli("--data-dir", str(self.hub), "--preview-undo", rid)
        self.assertEqual((rc3, err3, out3["status"], out3["reversible"]), (0, "", "ok", 1))
        rc4, out4, raw_out4, err4 = self.run_cli("--data-dir", str(self.hub), "--undo")
        self.assertEqual((rc4, err4, out4["status"], out4["reverted"], out4["receipt_id"]), (0, "", "ok", 1, rid))
        for m in markers:
            self.assertNotIn(m, raw_out3 + err3 + raw_out4 + err4)

        # 4. Error output never leaks paths or tracebacks.
        rc5, out5, raw_out5, err5 = self.run_cli("--data-dir", str(self.root / "MissingPrivatePathMarker99"))
        self.assertEqual((rc5, err5, out5["status"]), (1, "", "error"))
        self.assertNotIn("MissingPrivatePathMarker99", raw_out5 + err5)
        self.assertNotIn("Traceback", raw_out5 + err5)

        # 5. Missing --data-dir fails closed without touching default home Hub.
        rc6, out6, _raw_out6, err6 = self.run_cli()
        self.assertEqual((rc6, err6, out6["status"]), (2, "", "error"))

        # 6. --plan without --apply fails with exit 2 and no echo.
        rc7, out7, raw_out7, err7 = self.run_cli("--data-dir", str(self.hub), "--plan", "PrivatePlanMarker")
        self.assertEqual((rc7, err7, out7["status"]), (2, "", "error"))
        self.assertNotIn("PrivatePlanMarker", raw_out7 + err7)

        # 7. RAW_MEMORY_DATA_DIR env fallback + explicit --plan apply flow.
        self.write_jsonl(
            "second.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "cli_2",
                    "createTime": _epoch_sec(self.ts_200d + 10_000),
                    "senderName": "成员甲",
                    "content": "第二条验证计划绑定",
                    "sessionId": "wxid_cli_secret",
                    "sessionName": "PrivateSessionMarker99",
                }
            ],
            base_dir=secret_dir,
        )
        rc8, prev8, _, err8 = self.run_cli(env_override={"RAW_MEMORY_DATA_DIR": str(self.hub)})
        self.assertEqual((rc8, err8, prev8["eligible"]), (0, "", 1))
        rc9, app9, _, err9 = self.run_cli(
            "--apply", "--plan", prev8["plan"], env_override={"RAW_MEMORY_DATA_DIR": str(self.hub)}
        )
        self.assertEqual((rc9, err9, app9["status"], app9["created"]), (0, "", "ok", 1))

    def test_mid_batch_file_mutation_aborts_and_remains_undoable(self):
        target = self.write_jsonl(
            "mutating.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": f"m_{i}",
                    "createTime": _epoch_sec(self.ts_120d + i * 10_000),
                    "senderName": "成员甲",
                    "content": f"文件变更前消息{i}",
                    "sessionId": "wxid_mut",
                    "sessionName": "变更测试",
                }
                for i in range(2)
            ],
        )
        original_ingest = HubStore.ingest_event
        count = 0

        def mutate_file(store, *args, **kwargs):
            nonlocal count
            count += 1
            res = original_ingest(store, *args, **kwargs)
            if count == 1:
                st = target.stat()
                os.utime(target, ns=(st.st_atime_ns, st.st_mtime_ns + 5_000_000))
            return res

        with patch.object(HubStore, "ingest_event", mutate_file), self.assertRaises(ValueError):
            archive.apply(self.hub)
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)
        self.assertEqual(archive.undo(self.hub)["reverted"], 1)

    def test_ambiguous_same_title_sessions_do_not_falsely_dedup_ambient(self):
        # Two distinct non-ambient sessions share the title "同名群".
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "actor": "成员甲",
                "t_start": self.ts_400d,
                "context": {"session_id": "wx_other_room", "session_name": "同名群"},
                "content": {"text": "另一个群的历史"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wx_other_room:old_1"},
            }
        )
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "actor": "成员甲",
                "t_start": self.ts_120d + 1_000,
                "context": {"session_id": source.sid("同名群"), "session_name": "同名群", "is_group": True},
                "content": {"text": "同步进度"},
                "privacy": {"tier": "local_only"},
                "provenance": {"connector": "wechat-ocr", "source_id": "ocr-ambig-1"},
            }
        )
        self.write_std_wechat_json(
            "ambig.json",
            [
                {
                    "type": 1,
                    "serverId": "amb_1",
                    "sender": "u_peer",
                    "timestamp": _epoch_sec(self.ts_120d),
                    "content": "同步进度",
                }
            ],
            session_id="wx_this_room",
            session_name="同名群",
        )
        prev = archive.preview(self.hub)
        self.assertEqual((prev["cross_channel_existing"], prev["eligible"]), (0, 1))

    def test_multiple_batches_scoped_undo_and_symlinked_receipt_dir(self):
        self.write_jsonl(
            "b1.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b1_1",
                    "createTime": _epoch_sec(self.ts_200d),
                    "senderName": "成员甲",
                    "content": "第一批消息",
                    "sessionId": "wxid_batch",
                    "sessionName": "批次组",
                }
            ],
        )
        r1 = archive.apply(self.hub)
        self.assertEqual(r1["created"], 1)

        self.write_jsonl(
            "b2.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b2_1",
                    "createTime": _epoch_sec(self.ts_200d + 60_000),
                    "senderName": "成员甲",
                    "content": "第二批消息",
                    "sessionId": "wxid_batch",
                    "sessionName": "批次组",
                }
            ],
        )
        r2 = archive.apply(self.hub)
        self.assertEqual(r2["created"], 1)
        self.assertNotEqual(r1["receipt_id"], r2["receipt_id"])

        # Default undo reverts ONLY latest (batch 2); repeat does NOT cascade to batch 1.
        u_latest = archive.undo(self.hub)
        self.assertEqual((u_latest["receipt_id"], u_latest["reverted"]), (r2["receipt_id"], 1))
        self.assertEqual(archive.undo(self.hub)["reverted"], 0)
        self.assertEqual(len(self.store.list_raw(agent=False, sources=["wechat"])), 1)

        # Explicit undo of batch 1 reverts batch 1.
        u_first = archive.undo(self.hub, receipt_id=r1["receipt_id"])
        self.assertEqual((u_first["receipt_id"], u_first["reverted"]), (r1["receipt_id"], 1))
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

        # Symlinked receipt dir fails closed before writing any event.
        outside_rcpt = self.root / "outside_rcpt"
        outside_rcpt.mkdir(mode=0o700)
        rdir = self.receipt_dir()
        for f in rdir.iterdir():
            f.unlink()
        rdir.rmdir()
        rdir.symlink_to(outside_rcpt)
        self.write_jsonl(
            "b3.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b3_1",
                    "createTime": _epoch_sec(self.ts_200d + 120_000),
                    "senderName": "成员甲",
                    "content": "第三批不应落库",
                    "sessionId": "wxid_batch",
                    "sessionName": "批次组",
                }
            ],
        )
        with self.assertRaises(ValueError):
            archive.apply(self.hub)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])
        self.assertEqual(list(outside_rcpt.iterdir()), [])

    def test_corrupt_file_future_timestamp_scan_cap_and_dataless_placeholder(self):
        # Corrupt file + valid file with future timestamp + normal messages
        (self.archive_dir / "broken.json").write_text("{not valid json", encoding="utf-8")
        # Sibling lower-fidelity .txt sharing stem with valid .jsonl should be deduplicated by stem priority
        (self.archive_dir / "good.txt").write_text(
            "Alice 2025-01-01 10:00\nignored sibling\nBob 2025-01-01 10:01\nignored\n", encoding="utf-8"
        )
        self.write_jsonl(
            "good.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "fut_1",
                    "createTime": _epoch_sec(self.now + 3_600_000),
                    "senderName": "成员甲",
                    "content": "未来时间应跳过",
                    "sessionId": "wxid_edge",
                    "sessionName": "边界组",
                },
                {
                    "platform": "wechat",
                    "serverId": "ok_e1",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "有效边界消息一",
                    "sessionId": "wxid_edge",
                    "sessionName": "边界组",
                },
                {
                    "platform": "wechat",
                    "serverId": "ok_e2",
                    "createTime": _epoch_sec(self.ts_120d + 10_000),
                    "senderName": "成员甲",
                    "content": "有效边界消息二",
                    "sessionId": "wxid_edge",
                    "sessionName": "边界组",
                },
            ],
        )
        prev = archive.preview(self.hub)
        self.assertEqual(prev["status"], "degraded")
        self.assertEqual((prev["files_scanned"], prev["unreadable_files"]), (2, 1))
        self.assertEqual((prev["invalid_time"], prev["eligible"]), (1, 2))

        # Event cap bounds parsing cleanly.
        with patch.object(archive, "MAX_EVENTS_PER_RUN", 2):
            capped = archive.preview(self.hub)
        self.assertTrue(capped["scan_capped"])
        self.assertEqual(capped["status"], "degraded")
        self.assertEqual(capped["parsed_messages"], 2)

        # Simulated SF_DATALESS cloud placeholder is skipped without opening.
        stub_path = self.archive_dir / "cloud_stub.jsonl"
        stub_path.write_text("should never be read\n", encoding="utf-8")
        orig_placeholder = archive.is_placeholder

        def fake_placeholder(path, info):
            return path.name == "cloud_stub.jsonl" or orig_placeholder(path, info)

        with patch.object(archive, "is_placeholder", side_effect=fake_placeholder):
            res_ph = archive.preview(self.hub)
        self.assertEqual(res_ph["skipped_unsafe_files"], 1)

        # Tilde watch_dir overlap with local_archive_dirs under isolated HOME fails closed.
        fake_home = self.root / "fake_home"
        sub_exp = fake_home / "Downloads" / "MyWeChatExports"
        sub_exp.mkdir(parents=True)
        self.configure_canonical(
            local_archive_dirs=[str(sub_exp)],
            watch_dirs=["~/Downloads/MyWeChatExports"],
        )
        with patch.dict(os.environ, {"HOME": str(fake_home)}), self.assertRaises(ValueError):
            archive.preview(self.hub)

        # Broad ~/Downloads itself fails closed even without watch_dirs overlap.
        self.configure_canonical(local_archive_dirs=[str(fake_home / "Downloads")], watch_dirs=[])
        with patch.dict(os.environ, {"HOME": str(fake_home)}), self.assertRaises(ValueError):
            archive.preview(self.hub)

        # Dedicated subfolder under ~/Downloads succeeds when not in watch_dirs!
        self.configure_canonical(local_archive_dirs=[str(sub_exp)], watch_dirs=[])
        with patch.dict(os.environ, {"HOME": str(fake_home)}):
            ok_sub = archive.preview(self.hub)
        self.assertEqual((ok_sub["status"], ok_sub["dirs_configured"], ok_sub["files_scanned"]), ("ok", 1, 0))

    def test_default_allowed_tier_redacted_fails_closed_in_canonical_and_legacy(self):
        self.write_jsonl(
            "red.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "red_1",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "默认脱敏策略下的正文",
                    "sessionId": "5001@chatroom",
                    "sessionName": "脱敏群",
                }
            ],
        )
        # Canonical default_allowed_tier == "redacted" fails closed before scanning.
        self.configure_canonical(default_allowed_tier="redacted", allow_sessions=["5001@chatroom"])
        with self.assertRaises(archive.LocalArchiveError) as ctx_c:
            archive.preview(self.hub)
        self.assertEqual(ctx_c.exception.reason, "redacted_scope")
        with self.assertRaises(archive.LocalArchiveError):
            archive.apply(self.hub)
        self.assertEqual(self.store.list_raw(agent=False, sources=["wechat"]), [])

        # Legacy default_allowed_tier == "redacted" also fails closed even when canonical is shareable.
        self.configure_canonical(default_allowed_tier="shareable")
        self.configure_legacy({"default_allowed_tier": "redacted"})
        with self.assertRaises(archive.LocalArchiveError) as ctx_l:
            archive.preview(self.hub)
        self.assertEqual(ctx_l.exception.reason, "redacted_scope")

        # default_allowed_tier == "local_only" remains allowed because imports are always strictly local_only.
        self.legacy_path.unlink()
        self.configure_canonical(default_allowed_tier="local_only")
        self.assertEqual(archive.preview(self.hub)["eligible"], 1)

    def test_ambient_alias_does_not_hijack_distinct_wxid_sharing_title(self):
        amb_sid = source.sid("张伟")
        self.configure_canonical(
            session_aliases={amb_sid: "wxid_zhangwei_1"},
            session_display_names={"wxid_zhangwei_1": "张伟 (同事)"},
            exclude_sessions=["wxid_zhangwei_1"],
        )
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "t_start": self.ts_120d - 3_600_000,
                "t_end": self.ts_120d - 3_600_000,
                "actor": "张伟",
                "device_id": "test-mac",
                "content": {"title": "张伟 · 张伟", "text": "工作消息"},
                "context": {"session_id": "wxid_zhangwei_1", "session_name": "张伟", "is_group": False},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_zhangwei_1:w1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.ts_120d,
                "t_end": self.ts_120d,
                "actor": "张伟",
                "device_id": "test-mac",
                "content": {"title": "张伟 · 张伟", "text": "收到"},
                "context": {"session_id": amb_sid, "session_name": "张伟", "is_group": False},
                "provenance": {"connector": "wechat-ocr", "source_id": "wechat:ocr:zw1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        self.write_std_wechat_json(
            "zw2.json",
            [
                {
                    "type": 1,
                    "serverId": "zw2_m1",
                    "sender": "u_zw2",
                    "timestamp": _epoch_sec(self.ts_120d),
                    "content": "收到",
                },
                {
                    "type": 1,
                    "serverId": "zw2_m2",
                    "sender": "u_zw2",
                    "timestamp": _epoch_sec(self.ts_120d + 60_000),
                    "content": "家里晚饭吃什么",
                },
            ],
            session_id="wxid_zhangwei_2",
            session_name="张伟",
            chat_type="private",
            members=[
                {"platformId": "u_self", "accountName": "OwnerAlias", "isSelf": True},
                {"platformId": "u_zw2", "accountName": "张伟", "isSelf": False},
            ],
        )
        # Also test wxid_zhangwei_1 itself IS excluded, while wxid_zhangwei_2 is NOT hijacked!
        self.write_std_wechat_json(
            "zw1.json",
            [
                {
                    "type": 1,
                    "serverId": "zw1_m1",
                    "sender": "u_zw1",
                    "timestamp": _epoch_sec(self.ts_120d + 120_000),
                    "content": "同事独有消息",
                },
            ],
            session_id="wxid_zhangwei_1",
            session_name="张伟",
            chat_type="private",
            members=[
                {"platformId": "u_zw1", "accountName": "张伟", "isSelf": False},
            ],
        )
        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["cross_channel_existing"], prev["excluded"]), (2, 0, 1))
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 2)
        zw2_rows = [
            r
            for r in self.store.list_raw(agent=False, sources=["wechat"])
            if r["provenance"]["source_id"].startswith("wechat:wxid_zhangwei_2:")
        ]
        self.assertEqual(len(zw2_rows), 2)
        self.assertEqual({r["context"]["session_name"] for r in zw2_rows}, {"张伟"})

        # When wxid_zhangwei_1 is NOT excluded, its own message STILL deduplicates via explicit amb_sid alias.
        self.configure_canonical(exclude_sessions=[])
        self.write_std_wechat_json(
            "zw1_dup.json",
            [
                {
                    "type": 1,
                    "serverId": "zw1_m_dup",
                    "sender": "u_zw1",
                    "timestamp": _epoch_sec(self.ts_120d),
                    "content": "收到",
                },
            ],
            session_id="wxid_zhangwei_1",
            session_name="张伟",
            chat_type="private",
            members=[{"platformId": "u_zw1", "accountName": "张伟", "isSelf": False}],
        )
        prev2 = archive.preview(self.hub)
        self.assertEqual((prev2["cross_channel_existing"], prev2["eligible"]), (1, 1))

    def test_flat_export_chatroom_and_conflicting_senders_do_not_over_attribute(self):
        # Notification without (N) in title has is_group=False, actor='Alice'.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.ts_120d,
                "t_end": self.ts_120d,
                "actor": "Alice",
                "device_id": "test-mac",
                "content": {"title": "研发群 · Alice", "text": "好的"},
                "context": {"session_id": source.sid("研发群"), "session_name": "研发群", "is_group": False},
                "provenance": {"connector": "wechat-notification", "source_id": "wechat:notif:flat1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.ts_120d + 10_000,
                "t_end": self.ts_120d + 10_000,
                "actor": "Carol",
                "device_id": "test-mac",
                "content": {"title": "无后缀讨论 · Carol", "text": "同意"},
                "context": {"session_id": source.sid("无后缀讨论"), "session_name": "无后缀讨论", "is_group": False},
                "provenance": {"connector": "wechat-notification", "source_id": "wechat:notif:flat2"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        self.write_jsonl(
            "group_flat.jsonl",
            [
                # @chatroom with different sender Bob -> must NOT be dropped against Alice, and must set is_group=True!
                {
                    "platform": "wechat",
                    "serverId": "bob_msg_1",
                    "createTime": _epoch_sec(self.ts_120d + 2_000),
                    "senderName": "Bob",
                    "content": "好的",
                    "sessionId": "2001@chatroom",
                    "sessionName": "研发群",
                },
                # @chatroom with SAME sender Alice -> proven cross-channel match!
                {
                    "platform": "wechat",
                    "serverId": "alice_msg_1",
                    "createTime": _epoch_sec(self.ts_120d + 1_000),
                    "senderName": "Alice",
                    "content": "好的",
                    "sessionId": "2001@chatroom",
                    "sessionName": "研发群",
                },
                # Non-@chatroom session with concrete distinct sender Dave vs Carol -> must NOT be dropped!
                {
                    "platform": "wechat",
                    "serverId": "dave_msg_1",
                    "createTime": _epoch_sec(self.ts_120d + 12_000),
                    "senderName": "Dave",
                    "content": "同意",
                    "sessionId": "room_no_suffix",
                    "sessionName": "无后缀讨论",
                },
            ],
        )
        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["cross_channel_existing"]), (2, 1))
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 2)
        bob_row = next(
            r
            for r in self.store.list_raw(agent=False, sources=["wechat"])
            if r["provenance"]["source_id"] == "wechat:2001@chatroom:bob_msg_1"
        )
        self.assertTrue(bob_row["context"]["is_group"])

    def test_in_batch_same_serverid_recall_credential_media_and_dropped_recall_conflict(self):
        # Overlapping old + new exports where newer export replaces same serverId with:
        # 1) plain recall notice with re-edit suffix
        # 2) exact plain recall silently dropped by Hub chat.py
        # 3) OTP credential
        # 4) image media type
        # 5) CSV non-text type
        self.write_jsonl(
            "01_old.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "srv_rec",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "应被撤回的正文一",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_rec_exact",
                    "createTime": _epoch_sec(self.ts_120d + 500),
                    "senderName": "成员甲",
                    "content": "应被撤回的正文二",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_cred",
                    "createTime": _epoch_sec(self.ts_120d + 1_000),
                    "senderName": "成员甲",
                    "content": "伪装普通文本",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_img",
                    "createTime": _epoch_sec(self.ts_120d + 2_000),
                    "senderName": "成员甲",
                    "content": "与媒体冲突文本",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_clean",
                    "createTime": _epoch_sec(self.ts_120d + 3_000),
                    "senderName": "成员甲",
                    "content": "完全无冲突的普通文本",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
            ],
        )
        self.write_jsonl(
            "02_new.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "srv_rec",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "成员甲撤回了一条消息，重新编辑",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_rec_exact",
                    "createTime": _epoch_sec(self.ts_120d + 500),
                    "senderName": "成员甲",
                    "content": "成员甲撤回了一条消息",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_cred",
                    "createTime": _epoch_sec(self.ts_120d + 1_000),
                    "senderName": "成员甲",
                    "content": "登录验证码 654321",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
                {
                    "platform": "wechat",
                    "serverId": "srv_img",
                    "createTime": _epoch_sec(self.ts_120d + 2_000),
                    "senderName": "成员甲",
                    "type": "image",
                    "content": "图",
                    "sessionId": "3001@chatroom",
                    "sessionName": "群三",
                },
            ],
        )
        prev = archive.preview(self.hub)
        self.assertEqual(prev["eligible"], 1)
        self.assertEqual(prev["conflict"], 4)
        self.assertEqual(archive.apply(self.hub)["created"], 1)
        stored = self.store.list_raw(agent=False, sources=["wechat"])
        self.assertEqual([r["content"]["text"] for r in stored], ["完全无冲突的普通文本"])

    def test_unsupported_media_placeholders_and_cjk_credential_edge_cases_blocked(self):
        (self.archive_dir / "media.csv").write_text(
            "platform,session_id,session_name,timestamp,sender,type,content,serverId\n"
            f"wechat,4001@chatroom,媒体群,{_epoch_sec(self.ts_120d)},成员甲,voice,[语音] 12秒,csv_v1\n"
            f"wechat,4001@chatroom,媒体群,{_epoch_sec(self.ts_120d + 1000)},成员甲,file,机密合同.pdf,csv_f1\n"
            f"wechat,4001@chatroom,媒体群,{_epoch_sec(self.ts_120d + 2000)},成员甲,image,photo.png,csv_i1\n"
            f"wechat,4001@chatroom,媒体群,{_epoch_sec(self.ts_120d + 3000)},成员甲,transfer,转账200,csv_t1\n",
            encoding="utf-8",
        )
        self.write_jsonl(
            "delta_non_text.jsonl",
            [
                {
                    "schema": "wechat-archive-delta/v1",
                    "op": "upsert",
                    "uid": f"d_{ltype}",
                    "payload": {
                        "session_username": "4001@chatroom",
                        "sender_username": "u1",
                        "create_time": _epoch_sec(self.ts_120d + 10_000 + idx * 1000),
                        "local_type": ltype,
                        "message_content": f"非文本载荷 {ltype}",
                    },
                }
                for idx, ltype in enumerate((34, 42, 48, 49, 50, 419430449, 436207665))
            ],
        )
        non_text_and_placeholders = [
            "[红包]",
            "[微信红包] 恭喜发财",
            "[转账] 已收款",
            "[名片] 张三",
            "[小程序] 美团",
            "[聊天记录]",
            "[语音通话] 通话时长 01:05",
            "[视频通话] 已取消",
            "[Draft] pending note",
            "【草稿】待发消息",
            "[Location] 人民广场",
            "[Red Packet] 88",
            "[图片] photo.jpg",
        ]
        creds = [
            "你的OTP是849201，请勿泄露",
            "登录passcode是739104",
            "我的password:MySecret999",
            "token=live_abcdef1234567890abcdef",
            "pwd=MySecret999Pass",
            "口令：Abc123456",
            "PIN: 987654",
            "2FA: 482910",
            "access_token=AbCdEfGhIjKlMnOpQrStUvWx",
            "passwd: MyP@sswordAbc",
            "请用码 123456789 登录",
        ]
        ordinary = [
            "下周评审密码策略文档，把PIN图标置顶一下",
            "普通中文和英文混合消息一切正常",
        ]
        rows = []
        base_ts = self.ts_120d + 100_000
        for idx, text in enumerate(non_text_and_placeholders + creds + ordinary):
            rows.append(
                {
                    "platform": "wechat",
                    "serverId": f"m_{idx}",
                    "createTime": _epoch_sec(base_ts + idx * 1000),
                    "senderName": "成员甲",
                    "content": text,
                    "sessionId": "4001@chatroom",
                    "sessionName": "媒体群",
                }
            )
        self.write_jsonl("edge_cases.jsonl", rows)

        prev = archive.preview(self.hub)
        self.assertEqual(prev["eligible"], len(ordinary))
        self.assertGreaterEqual(prev["protected"], len(creds))
        self.assertEqual(archive.apply(self.hub)["created"], len(ordinary))
        saved = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(saved, set(ordinary))

    def test_zero_event_failed_apply_cleans_orphan_receipt_and_failed_write_does_not_survive_cold_rebuild(self):
        # Batch 1 succeeds and creates a valid receipt.
        self.write_jsonl(
            "b1.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b1_1",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "成员甲",
                    "content": "第一批已确认消息",
                    "sessionId": "6001@chatroom",
                    "sessionName": "批测试群",
                }
            ],
        )
        r1 = archive.apply(self.hub)
        self.assertEqual(r1["created"], 1)

        # Batch 2 fails BEFORE first write -> orphan receipt MUST be removed so latest undo still targets r1!
        self.write_jsonl(
            "b2.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b2_1",
                    "createTime": _epoch_sec(self.ts_120d + 10_000),
                    "senderName": "成员甲",
                    "content": "第二批预检失败未写入",
                    "sessionId": "6001@chatroom",
                    "sessionName": "批测试群",
                },
                {
                    "platform": "wechat",
                    "serverId": "b2_2",
                    "createTime": _epoch_sec(self.ts_120d + 20_000),
                    "senderName": "成员甲",
                    "content": "第二批写库异常不应复活",
                    "sessionId": "6001@chatroom",
                    "sessionName": "批测试群",
                },
            ],
        )
        with patch.object(
            archive, "_verify_same_state", side_effect=archive.LocalArchiveError("state_changed", "mutated")
        ), self.assertRaises(archive.LocalArchiveError):
            archive.apply(self.hub)

        pu = archive.preview_undo(self.hub)
        self.assertEqual((pu["receipt_id"], pu["reversible"]), (r1["receipt_id"], 1))
        self.assertEqual(len(list(self.receipt_dir().iterdir())), 1)

        # Now simulate a mid-write failure AFTER HubStore appends to L0 but BEFORE SQLite commits!
        # Row 1 (b2_1) commits normally; Row 2 (b2_2) runs ingest_event (appending to L0) and then raises
        # inside batch_write so SQLite rolls back b2_2!
        orig_ingest = HubStore.ingest_event
        calls = {"n": 0}

        def fail_after_l0_append_on_second(store, payload, *args, **kwargs):
            calls["n"] += 1
            res = orig_ingest(store, payload, *args, **kwargs)
            if calls["n"] == 2:
                raise OSError("Simulated SQLite commit failure after L0 append")
            return res

        with patch.object(HubStore, "ingest_event", fail_after_l0_append_on_second), self.assertRaises(
            archive.LocalArchiveError
        ):
            archive.apply(self.hub)

        # SQLite has ONLY b1_1 and confirmed b2_1 (NOT unconfirmed b2_2).
        active_before = {r["content"]["text"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(active_before, {"第一批已确认消息", "第二批预检失败未写入"})

        # Cold rebuild (delete SQLite completely and replay from L0): unconfirmed b2_2 MUST NOT resurrect!
        self.store.close()
        (self.hub / "hub.sqlite3").unlink()
        rebuilt = HubStore(self.hub)
        self.addCleanup(rebuilt.close)
        rebuilt.rebuild_from_l0()
        active_after = {r["content"]["text"] for r in rebuilt.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(active_after, {"第一批已确认消息", "第二批预检失败未写入"})
        self.assertNotIn("第二批写库异常不应复活", active_after)

        # Also prove 0-confirmed mid-write failure (row 1 fails after L0 append) leaves 0 unconfirmed rows on cold rebuild
        # AND cleans up its unused receipt!
        self.write_jsonl(
            "b3.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "b3_1",
                    "createTime": _epoch_sec(self.ts_120d + 30_000),
                    "senderName": "成员甲",
                    "content": "第三批首条失败不应复活",
                    "sessionId": "6001@chatroom",
                    "sessionName": "批测试群",
                }
            ],
        )
        receipts_before_b3 = sorted(p.name for p in self.receipt_dir().iterdir())

        def fail_first_after_l0(store, payload, *args, **kwargs):
            orig_ingest(store, payload, *args, **kwargs)
            raise OSError("Simulated failure on first row after L0 append")

        with patch.object(HubStore, "ingest_event", fail_first_after_l0), self.assertRaises(
            archive.LocalArchiveError
        ):
            archive.apply(self.hub)
        self.assertEqual(sorted(p.name for p in self.receipt_dir().iterdir()), receipts_before_b3)
        rebuilt.close()
        (self.hub / "hub.sqlite3").unlink()
        rebuilt2 = HubStore(self.hub)
        self.addCleanup(rebuilt2.close)
        rebuilt2.rebuild_from_l0()
        active_after2 = {r["content"]["text"] for r in rebuilt2.list_raw(agent=False, sources=["wechat"])}
        self.assertNotIn("第三批首条失败不应复活", active_after2)

    def test_mixed_jsonl_unverified_row_rejected_and_zip_duplicate_basename_isolated(self):
        self.write_jsonl(
            "mixed.jsonl",
            [
                {
                    "_type": "header",
                    "meta": {
                        "platform": "wechat",
                        "type": "group",
                        "groupId": "9100@chatroom",
                        "name": "混合群",
                    },
                },
                {
                    "_type": "message",
                    "type": 1,
                    "serverId": "wx_ok",
                    "sender": "成员甲",
                    "timestamp": _epoch_sec(self.ts_120d),
                    "content": "正常标准消息",
                },
                {
                    "serverId": "no_plat",
                    "createTime": _epoch_sec(self.ts_120d + 1_000),
                    "senderName": "Bob",
                    "content": "无平台声明行",
                    "sessionId": "other_room",
                    "sessionName": "未知",
                },
            ],
        )
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.writestr(
                "telegram/chat.csv",
                f"platform,session_id,session_name,timestamp,sender,content,serverId\n"
                f"telegram,tg1,TG,{_epoch_sec(self.ts_120d)},Alice,TG msg,tg_1\n",
            )
            zf.writestr(
                "wechat/chat.csv",
                f"platform,session_id,session_name,timestamp,sender,content,serverId\n"
                f"wechat,wx1,WX,{_epoch_sec(self.ts_120d + 2_000)},Alice,WX msg,wx_1\n",
            )
        (self.archive_dir / "bundle.zip").write_bytes(buf.getvalue())

        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["non_wechat"]), (2, 2))
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 2)
        sids = {r["provenance"]["source_id"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(sids, {"wechat:9100@chatroom:wx_ok", "wechat:wx1:wx_1"})

    def test_cross_channel_distinguishes_actors_unattributed_group_and_one_to_one_matching(self):
        # 1. Single unattributed notification (actor == room title, is_group=False) must NOT drop
        #    distinct concrete senders in a non-@chatroom flat export.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.ts_120d,
                "t_end": self.ts_120d,
                "actor": "产品讨论组",
                "device_id": "test-mac",
                "content": {"title": "产品讨论组 · 产品讨论组", "text": "好的"},
                "context": {"session_id": source.sid("产品讨论组"), "session_name": "产品讨论组", "is_group": False},
                "provenance": {"connector": "wechat-notification", "source_id": "wechat:notif:unattr1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        # 2. Single unattributed notification with actor="peer" must NOT drop a concrete sender.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.ts_120d + 10_000,
                "t_end": self.ts_120d + 10_000,
                "actor": "peer",
                "device_id": "test-mac",
                "content": {"title": "单人通知群 · peer", "text": "收到"},
                "context": {"session_id": source.sid("单人通知群"), "session_name": "单人通知群", "is_group": False},
                "provenance": {"connector": "wechat-notification", "source_id": "wechat:notif:peer1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        # 3. Single concrete group notification from Alice must match AT MOST ONE of two distinct serverIds 2s apart,
        #    even when the further-away message appears earlier in the file.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "notification_message",
                "t_start": self.ts_120d + 20_000,
                "t_end": self.ts_120d + 20_000,
                "actor": "Alice",
                "device_id": "test-mac",
                "content": {"title": "项目三群 · Alice", "text": "收到"},
                "context": {"session_id": source.sid("项目三群"), "session_name": "项目三群", "is_group": True},
                "provenance": {"connector": "wechat-notification", "source_id": "wechat:notif:alice1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        # 4. Single self-sent OCR visible_message must match AT MOST ONE of two distinct self-sent messages 2s apart.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.ts_120d + 40_000,
                "t_end": self.ts_120d + 40_000,
                "actor": "self",
                "device_id": "test-mac",
                "content": {"title": "单聊丙 · self", "text": "明白"},
                "context": {
                    "session_id": source.sid("单聊丙"),
                    "session_name": "单聊丙",
                    "is_group": False,
                    "bubble_side": "self",
                },
                "provenance": {"connector": "wechat-ocr", "source_id": "wechat:ocr:self1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )
        # 5. Single 1:1 DM OCR visible_message with actor="peer" matches AT MOST ONE DM message from that peer.
        self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.ts_120d + 60_000,
                "t_end": self.ts_120d + 60_000,
                "actor": "peer",
                "device_id": "test-mac",
                "content": {"title": "单聊丙 · peer", "text": "好的"},
                "context": {
                    "session_id": source.sid("单聊丙"),
                    "session_name": "单聊丙",
                    "is_group": False,
                    "bubble_side": "peer",
                },
                "provenance": {"connector": "wechat-ocr", "source_id": "wechat:ocr:dmpeer1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )

        self.write_jsonl(
            "cc_strict.jsonl",
            [
                {
                    "platform": "wechat",
                    "serverId": "g_alice",
                    "createTime": _epoch_sec(self.ts_120d),
                    "senderName": "Alice",
                    "content": "好的",
                    "sessionId": "room_prod_01",
                    "sessionName": "产品讨论组",
                },
                {
                    "platform": "wechat",
                    "serverId": "g_bob",
                    "createTime": _epoch_sec(self.ts_120d + 2_000),
                    "senderName": "Bob",
                    "content": "好的",
                    "sessionId": "room_prod_01",
                    "sessionName": "产品讨论组",
                },
                {
                    "platform": "wechat",
                    "serverId": "p_only",
                    "createTime": _epoch_sec(self.ts_120d + 10_000),
                    "senderName": "Carol",
                    "content": "收到",
                    "sessionId": "room_peer_01",
                    "sessionName": "单人通知群",
                },
                # Reverse order (a_2 before a_1): closest match a_1 (delta=0) should consume alice1; a_2 remains eligible!
                {
                    "platform": "wechat",
                    "serverId": "a_2",
                    "createTime": _epoch_sec(self.ts_120d + 22_000),
                    "senderName": "Alice",
                    "content": "收到",
                    "sessionId": "6003@chatroom",
                    "sessionName": "项目三群",
                },
                {
                    "platform": "wechat",
                    "serverId": "a_1",
                    "createTime": _epoch_sec(self.ts_120d + 20_000),
                    "senderName": "Alice",
                    "content": "收到",
                    "sessionId": "6003@chatroom",
                    "sessionName": "项目三群",
                },
                {
                    "platform": "wechat",
                    "serverId": "s_1",
                    "createTime": _epoch_sec(self.ts_120d + 40_000),
                    "senderName": "OwnerAlias",
                    "isSelf": True,
                    "content": "明白",
                    "sessionId": "wxid_dm_c",
                    "sessionName": "单聊丙",
                },
                {
                    "platform": "wechat",
                    "serverId": "s_2",
                    "createTime": _epoch_sec(self.ts_120d + 42_000),
                    "senderName": "OwnerAlias",
                    "isSelf": True,
                    "content": "明白",
                    "sessionId": "wxid_dm_c",
                    "sessionName": "单聊丙",
                },
                {
                    "platform": "wechat",
                    "serverId": "dm_p1",
                    "createTime": _epoch_sec(self.ts_120d + 60_000),
                    "senderName": "单聊丙",
                    "content": "好的",
                    "sessionId": "wxid_dm_c",
                    "sessionName": "单聊丙",
                },
                {
                    "platform": "wechat",
                    "serverId": "dm_p2",
                    "createTime": _epoch_sec(self.ts_120d + 62_000),
                    "senderName": "单聊丙",
                    "content": "好的",
                    "sessionId": "wxid_dm_c",
                    "sessionName": "单聊丙",
                },
            ],
        )

        prev = archive.preview(self.hub)
        # 9 total: a_1, s_1, dm_p1 matched 1-to-1 (3 cross_channel_existing); g_alice, g_bob, p_only, a_2, s_2, dm_p2 eligible (6)!
        self.assertEqual((prev["eligible"], prev["cross_channel_existing"]), (6, 3))
        applied = archive.apply(self.hub)
        self.assertEqual(applied["created"], 6)
        imported_sids = {
            r["provenance"]["source_id"]
            for r in self.store.list_raw(agent=False, sources=["wechat"])
            if r["kind"] == "message"
        }
        self.assertEqual(
            imported_sids,
            {
                "wechat:room_prod_01:g_alice",
                "wechat:room_prod_01:g_bob",
                "wechat:room_peer_01:p_only",
                "wechat:6003@chatroom:a_2",
                "wechat:wxid_dm_c:s_2",
                "wechat:wxid_dm_c:dm_p2",
            },
        )
        # Rescan is completely idempotent.
        rescan = archive.preview(self.hub)
        self.assertEqual((rescan["eligible"], rescan["existing"], rescan["cross_channel_existing"]), (0, 6, 3))

    def test_distinct_real_wxids_do_not_block_each_other_on_display_name_redaction(self):
        # Redacted and deleted rows in wxid_zhangwei_1 must NOT block distinct wxid_zhangwei_2 sharing display name "张伟".
        rid1 = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "t_start": self.ts_120d,
                "t_end": self.ts_120d,
                "actor": "张伟",
                "device_id": "test-mac",
                "content": {"title": "张伟 · 张伟", "text": "收到"},
                "context": {"session_id": "wxid_zhangwei_1", "session_name": "张伟", "is_group": False},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_zhangwei_1:m1"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )["event"]["id"]
        self.store.update_raw_privacy(rid1, "redacted")

        del1 = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "message",
                "t_start": self.ts_120d + 10_000,
                "t_end": self.ts_120d + 10_000,
                "actor": "张伟",
                "device_id": "test-mac",
                "content": {"title": "张伟 · 张伟", "text": "已撤回原文"},
                "context": {"session_id": "wxid_zhangwei_1", "session_name": "张伟", "is_group": False},
                "provenance": {"connector": archive.CONNECTOR, "source_id": "wechat:wxid_zhangwei_1:m_del"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )["event"]["id"]
        self.store.delete_raw(del1)

        # Unaliased ambient redacted row with exact text "敏感受限" still fails closed!
        amb_red = self.store.ingest_event(
            {
                "source": "wechat",
                "kind": "visible_message",
                "t_start": self.ts_120d + 20_000,
                "t_end": self.ts_120d + 20_000,
                "actor": "张伟",
                "device_id": "test-mac",
                "content": {"title": "张伟 · 张伟", "text": "敏感受限"},
                "context": {"session_id": source.sid("张伟"), "session_name": "张伟", "is_group": False},
                "provenance": {"connector": "wechat-ocr", "source_id": "wechat:ocr:amb_red"},
                "privacy": {"tier": "local_only", "locked": True, "device_bound": True},
            }
        )["event"]["id"]
        self.store.update_raw_privacy(amb_red, "redacted")

        self.configure_canonical(session_aliases={"wxid_zhangwei_1_old": "wxid_zhangwei_1"})

        self.write_std_wechat_json(
            "zw2.json",
            [
                # Distinct wxid_zhangwei_2 at same timestamp & text as wxid_zhangwei_1 redacted row -> ELIGIBLE!
                {"type": 1, "serverId": "zw2_1", "sender": "u2", "timestamp": _epoch_sec(self.ts_120d), "content": "收到"},
                # Distinct wxid_zhangwei_2 at same timestamp & text as wxid_zhangwei_1 deleted row -> ELIGIBLE!
                {"type": 1, "serverId": "zw2_2", "sender": "u2", "timestamp": _epoch_sec(self.ts_120d + 10_000), "content": "已撤回原文"},
                # Exact text match against unaliased ambient redacted row -> STILL FAIL CLOSED (redacted)!
                {"type": 1, "serverId": "zw2_amb", "sender": "u2", "timestamp": _epoch_sec(self.ts_120d + 20_000), "content": "敏感受限"},
            ],
            session_id="wxid_zhangwei_2",
            session_name="张伟",
            chat_type="private",
            members=[{"platformId": "u2", "accountName": "张伟", "isSelf": False}],
        )
        self.write_std_wechat_json(
            "zw1_alias.json",
            [
                # Explicitly aliased to wxid_zhangwei_1 -> STILL BLOCKED as redacted!
                {"type": 1, "serverId": "zw1_old_1", "sender": "u1", "timestamp": _epoch_sec(self.ts_120d), "content": "收到"},
            ],
            session_id="wxid_zhangwei_1_old",
            session_name="张伟",
            chat_type="private",
            members=[{"platformId": "u1", "accountName": "张伟", "isSelf": False}],
        )
        self.write_std_wechat_json(
            "zw1_withdrawn.json",
            [
                # Re-importing wxid_zhangwei_1's deleted serverId -> STILL BLOCKED as withdrawn!
                {"type": 1, "serverId": "m_del", "sender": "u1", "timestamp": _epoch_sec(self.ts_120d + 10_000), "content": "已撤回原文"},
            ],
            session_id="wxid_zhangwei_1",
            session_name="张伟",
            chat_type="private",
            members=[{"platformId": "u1", "accountName": "张伟", "isSelf": False}],
        )

        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["redacted"], prev["withdrawn"]), (2, 2, 1))
        self.assertEqual(archive.apply(self.hub)["created"], 2)

        # Explicit display-name exclusion ("张伟") still excludes wxid_zhangwei_2!
        self.configure_canonical(exclude_sessions=["张伟"])
        self.write_std_wechat_json(
            "zw2_excl.json",
            [{"type": 1, "serverId": "zw2_3", "sender": "u2", "timestamp": _epoch_sec(self.ts_120d + 30_000), "content": "新消息"}],
            session_id="wxid_zhangwei_2",
            session_name="张伟",
            chat_type="private",
            members=[{"platformId": "u2", "accountName": "张伟", "isSelf": False}],
        )
        prev_excl = archive.preview(self.hub)
        self.assertEqual((prev_excl["eligible"], prev_excl["excluded"]), (0, 6))

    def test_mixed_jsonl_whitespace_and_colliding_local_id_cannot_bypass_guards(self):
        mixed_lines = [
            {
                "_type": "header",
                "meta": {"platform": "wechat", "type": "group", "groupId": "9100@chatroom", "name": "混合群"},
            },
            # Line 2: Telegram generic row with whitespace localId (collides with record_index=2, local_id="" below!)
            {
                "platform": "telegram",
                "localId": "   ",
                "serverId": "tg_bypass",
                "createTime": _epoch_sec(self.ts_120d + 1_000),
                "senderName": "Bob",
                "content": "Telegram消息绕过校验",
                "sessionId": "tg_room",
                "sessionName": "TG群",
            },
            # Line 3: Platformless generic row with whitespace localId
            {
                "serverId": "noplat_bypass",
                "localId": "   ",
                "createTime": _epoch_sec(self.ts_120d + 2_000),
                "senderName": "Bob",
                "content": "无平台消息绕过校验",
                "sessionId": "unk_room",
                "sessionName": "未知群",
            },
            # Line 4: Delta voice (local_type=34) with whitespace local_id and no uid
            {
                "schema": "wechat-archive-delta/v1",
                "op": "upsert",
                "payload": {
                    "session_username": "9100@chatroom",
                    "sender_username": "u1",
                    "local_id": "   ",
                    "create_time": _epoch_sec(self.ts_120d + 3_000),
                    "local_type": 34,
                    "message_content": "无uid语音绕过",
                },
            },
            # Line 5: Explicit WeChat image row with padded localId
            {
                "platform": "wechat",
                "type": "image",
                "localId": "  pad_img  ",
                "serverId": "img_pad",
                "createTime": _epoch_sec(self.ts_120d + 4_000),
                "senderName": "成员甲",
                "content": "图片说明文字",
                "sessionId": "9100@chatroom",
                "sessionName": "混合群",
            },
            # Line 6: Valid explicit WeChat generic text row with whitespace localId -> ELIGIBLE!
            {
                "platform": "wechat",
                "localId": "   ",
                "serverId": "wx_gen_ok",
                "createTime": _epoch_sec(self.ts_120d + 5_000),
                "senderName": "成员甲",
                "content": "合法通用微信消息",
                "sessionId": "9100@chatroom",
                "sessionName": "混合群",
            },
            # Standard ChatLab message #1 (record_index=1, local_id="") -> ELIGIBLE!
            {
                "_type": "message",
                "type": 1,
                "serverId": "wx_ok_1",
                "sender": "成员甲",
                "timestamp": _epoch_sec(self.ts_120d),
                "content": "正常消息一",
            },
            # Standard ChatLab message #2 (record_index=2, local_id="") -> MUST NOT collide with line 2 Telegram row!
            {
                "_type": "message",
                "type": 1,
                "serverId": "wx_ok_2",
                "sender": "成员甲",
                "timestamp": _epoch_sec(self.ts_120d + 6_000),
                "content": "正常消息二",
            },
        ]
        self.write_jsonl("mixed_ws.jsonl", mixed_lines)
        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["non_wechat"], prev["non_text"]), (3, 2, 2))
        self.assertEqual(archive.apply(self.hub)["created"], 3)
        sids = {r["provenance"]["source_id"] for r in self.store.list_raw(agent=False, sources=["wechat"])}
        self.assertEqual(
            sids,
            {
                "wechat:9100@chatroom:wx_ok_1",
                "wechat:9100@chatroom:wx_ok_2",
                "wechat:9100@chatroom:wx_gen_ok",
            },
        )

        # Same mixed JSONL inside a ZIP archive member is also strictly guarded.
        (self.archive_dir / "mixed_ws.jsonl").unlink()
        zip_lines = [
            {
                "_type": "header",
                "meta": {"platform": "wechat", "type": "group", "groupId": "9101@chatroom", "name": "压缩混合群"},
            },
            {
                "_type": "message",
                "type": 1,
                "serverId": "zip_wx_ok",
                "sender": "成员甲",
                "timestamp": _epoch_sec(self.ts_120d + 10_000),
                "content": "压缩包合法消息",
            },
            {
                "platform": "telegram",
                "localId": "   ",
                "serverId": "zip_tg",
                "createTime": _epoch_sec(self.ts_120d + 11_000),
                "senderName": "Bob",
                "content": "压缩包TG绕过",
                "sessionId": "tg_room",
                "sessionName": "TG群",
            },
        ]
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as zf:
            zf.writestr("nested/mixed_ws.jsonl", "\n".join(json.dumps(r, ensure_ascii=False) for r in zip_lines) + "\n")
        (self.archive_dir / "mixed_bundle.zip").write_bytes(buf.getvalue())
        prev_zip = archive.preview(self.hub)
        self.assertEqual((prev_zip["eligible"], prev_zip["non_wechat"]), (1, 1))

    def test_legacy_display_name_exclusion_dup_keys_and_symlink_watch_overlap(self):
        # 6a. Canonical session_display_names override must NOT bypass legacy display-name exclusion or redaction.
        self.configure_canonical(
            session_display_names={"7001@chatroom": "普通项目群", "7002@chatroom": "公开讨论群"},
        )
        self.configure_legacy(
            {
                "default_allowed_tier": "shareable",
                "session_display_names": {"7001@chatroom": "机密财务群", "7002@chatroom": "脱敏法务群"},
                "exclude_sessions": ["机密财务群"],
                "session_tiers": {"脱敏法务群": "redacted"},
            }
        )
        self.write_std_wechat_json(
            "sec_excl.json",
            [{"type": 1, "serverId": "sec_1", "sender": "u1", "timestamp": _epoch_sec(self.ts_120d), "content": "机密内容"}],
            session_id="7001@chatroom",
            session_name="原名",
            chat_type="group",
            members=[{"platformId": "u1", "accountName": "成员甲", "isSelf": False}],
        )
        self.write_std_wechat_json(
            "sec_red.json",
            [{"type": 1, "serverId": "sec_2", "sender": "u1", "timestamp": _epoch_sec(self.ts_120d + 1_000), "content": "法务内容"}],
            session_id="7002@chatroom",
            session_name="原名二",
            chat_type="group",
            members=[{"platformId": "u1", "accountName": "成员甲", "isSelf": False}],
        )
        self.write_std_wechat_json(
            "other_ok.json",
            [{"type": 1, "serverId": "ok_1", "sender": "u1", "timestamp": _epoch_sec(self.ts_120d + 2_000), "content": "正常群消息"}],
            session_id="7003@chatroom",
            session_name="无关群",
            chat_type="group",
            members=[{"platformId": "u1", "accountName": "成员甲", "isSelf": False}],
        )
        prev = archive.preview(self.hub)
        self.assertEqual((prev["eligible"], prev["excluded"], prev["redacted"]), (1, 1, 1))

        # 6b. Duplicate JSON keys in legacy chat_allowlist.json fail closed with invalid_config.
        self.legacy_path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.legacy_path.write_text(
            '{"default_allowed_tier":"shareable","exclude_sessions":["7003@chatroom"],"exclude_sessions":[]}',
            encoding="utf-8",
        )
        with self.assertRaises(archive.LocalArchiveError) as cm_dup:
            archive.preview(self.hub)
        self.assertEqual(cm_dup.exception.reason, "invalid_config")
        self.legacy_path.unlink()

        # 6c. watch_dirs traversing a symlink to a non-existent child inside local_archive_dirs fails closed.
        sym = self.root / "sym_to_archive"
        sym.symlink_to(self.archive_dir)
        self.configure_canonical(watch_dirs=[str(sym / "future_sub")])
        with self.assertRaises(archive.LocalArchiveError) as cm_sym_canon:
            archive.preview(self.hub)
        self.assertEqual(cm_sym_canon.exception.reason, "overlapping_archive_dirs")

        # Also check symlink + parent traversal (sym / "future_sub" / "..") and legacy watch_dirs.
        self.configure_canonical(watch_dirs=[str(sym / "future_sub" / "..")])
        with self.assertRaises(archive.LocalArchiveError) as cm_sym_dotdot:
            archive.preview(self.hub)
        self.assertEqual(cm_sym_dotdot.exception.reason, "overlapping_archive_dirs")

        self.configure_canonical(watch_dirs=[])
        self.configure_legacy({"watch_dirs": [str(sym / "future_legacy_sub")]})
        with self.assertRaises(archive.LocalArchiveError) as cm_sym_legacy:
            archive.preview(self.hub)
        self.assertEqual(cm_sym_legacy.exception.reason, "overlapping_archive_dirs")


if __name__ == "__main__":
    unittest.main(verbosity=2)
