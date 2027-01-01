"""Synthetic export fields and privacy-safe delivery receipts."""
from __future__ import annotations

import codecs
import http.server
import inspect
import json
import os
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

from sync_inbox import (
    CANONICAL_CONFIG_RELPATH,
    LEGACY_CONFIG_RELPATH,
    MAX_CONFIG_BYTES,
    clean_message,
    decode_export,
    default_plugin_config,
    fail_closed_plugin_config,
    inspect_inbox_sync_scope,
    load_plugin_config,
    normalize_export_message,
    parse_message_metadata,
    sanitize_text,
    summary,
    validate_plugin_config,
)


class ExportTests(unittest.TestCase):
    def test_export_encodings_preserve_row_boundaries(self):
        sample = '模拟,合成文本\r\n标签,"测试,标点"\r\n'
        for encoding, bom in (
            ("utf-8", b""), ("utf-8-sig", b""), ("utf-16-le", codecs.BOM_UTF16_LE),
            ("utf-16-be", codecs.BOM_UTF16_BE), ("gbk", b""), ("gb18030", b""),
        ):
            with self.subTest(encoding=encoding):
                self.assertEqual(decode_export(bom + sample.encode(encoding)), sample)
        self.assertEqual(decode_export("示例😂".encode("gb18030")), "示例😂")

    def test_invalid_encoding_last_resort(self):
        self.assertEqual(decode_export(b"OK\xff"), "OK\ufffd")
        self.assertEqual(clean_message(decode_export(b"OK\xff")), "OK")

    def test_title_whitespace_and_body_layout(self):
        raw = "\t A\rB\r\nC\t \nD&nbsp; E\u3000F "
        self.assertEqual(sanitize_text(raw, title=True), "A B C D E F")
        self.assertEqual(clean_message("A\r\nB\tC"), "A\nB\tC")

    def test_hidden_characters(self):
        hidden = ("\ufffd\ufeff\ue000\uf8ff\u200b\u200e\u200f"
                  "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069"
                  "\x00\x01\x08\x0b\x0c\x0d\x1f\x7f&#x200B;&#xE123;&#65533;")
        self.assertEqual(clean_message("甲" + hidden + "乙"), "甲乙")
        self.assertEqual(clean_message(hidden), "")
        self.assertEqual(clean_message("中\u0301!\u0300 cafe\u0301 👍❤️😂"), "中! cafe\u0301 👍❤️😂")

    def test_join_controls_in_text_titles_and_cards(self):
        sample = "👨‍👩‍👧‍👦 👩‍💻 A\u200cB"
        self.assertEqual(clean_message(sample), sample)
        self.assertEqual(sanitize_text(sample, title=True), sample)
        self.assertEqual(clean_message("👨‍👩‍👧‍👦 👩&#x200d;💻 A&#8204;B"), sample)
        self.assertEqual(clean_message(f"<appmsg><title>{sample}</title></appmsg>"), sample)

    def test_entities_and_plain_text(self):
        raw = "&amp;&lt;&gt;&quot;&#39;&apos; &#20013;&#x1f44d; &amp;gt;"
        self.assertEqual(clean_message(raw), "&<>\"'' 中👍 &gt;")
        for text in ["收到", '{"k":1}', "if (x < 3 && y > 2)", "https://x.test/?a=1&copy=2", "👍👍", "===="]:
            self.assertEqual(clean_message(text), text)

    def test_link_card_allowlist(self):
        card = (
            '<appmsg appid="ignored"><title><![CDATA[合成\n 标题 &amp; &#x1F44D;]]></title>'
            '<des>示例\u200b&lt;3\u202c</des><url>https://x.test/?a=1&amp;b=2</url>'
            '<thumburl>ignored</thumburl><extra><title>ignored</title></extra></appmsg>'
        )
        expected = "合成 标题 & 👍\n示例<3\nhttps://x.test/?a=1&b=2"
        self.assertEqual(clean_message(card), expected)
        self.assertEqual(clean_message(decode_export(("<msg>" + card + "</msg>").encode("utf-16"))), expected)
        self.assertEqual(clean_message("<msg><title>示例</title></msg>"), "示例")
        self.assertEqual(clean_message("<msg><title>模拟\r标签</title></msg>"), "模拟 标签")
        self.assertEqual(clean_message("&lt;appmsg&gt;&lt;title&gt;模拟&lt;/title&gt;&lt;/appmsg&gt;"), "模拟")

    def test_card_bare_url_ampersands_and_single_decode(self):
        card = ("<appmsg><title>图文 &amp;lt;</title><des><![CDATA[模拟 &amp;lt;]]></des>"
                "<url>https://x.test/?a=1&copy=2&amp;lang=zh</url></appmsg>")
        self.assertEqual(clean_message(card), "图文 &lt;\n模拟 &lt;\nhttps://x.test/?a=1&copy=2&lang=zh")

    def test_prose_about_tags_is_preserved(self):
        for text in ["我们在代码里用 <msg> 表示结构体", "<msg> 字段是什么意思", "prefix <msg>partial",
                     "<appmsg> 和 <sysmsg> 是什么", "示例 <msg><title>说明</title></msg>",
                     "结构 </msg> 结束", "看一下 <sysmsg/>", "<msg>示例</msg> 是标签", "<msg>",
                     "<!DOCTYPE html><html>示例</html>", '<?xml version="1.0"?><note>示例</note>']:
            with self.subTest(text=text):
                self.assertEqual(clean_message(text), text)
        self.assertEqual(clean_message("&lt;msg&gt; 字段是什么意思"), "<msg> 字段是什么意思")

    def test_sender_and_xml_declaration_prefixes(self):
        card = "<msg><appmsg><title>合成卡片</title></appmsg></msg>"
        for prefix in ["fixture_sender:\n", '<?xml version="1.0"?>\n',
                       'fixture_sender:\r\n  <?xml version="1.0" encoding="UTF-8"?>\n']:
            with self.subTest(prefix=prefix):
                self.assertEqual(clean_message(prefix + card), "合成卡片")
                self.assertEqual(clean_message(prefix + "<sysmsg/>"), "")
                self.assertEqual(clean_message(prefix + "<msg><img"), "")
        escaped = "fixture_sender:\n&lt;appmsg&gt;&lt;title&gt;合成&lt;/title&gt;&lt;/appmsg&gt;"
        self.assertEqual(clean_message(escaped), "合成")

    def test_system_unknown_and_incomplete_envelopes(self):
        for text in [
            '<sysmsg type="notice"><title>ignored</title></sysmsg>',
            "<revokemsg>ignored</revokemsg>", "<pat>ignored</pat>", "<msg><pat/></msg>",
            "<msg><sysmsg><revokemsg>ignored</revokemsg></sysmsg></msg>",
            "<msg><img>ignored</img></msg>", "<appmsg><title>incomplete", '<msg type="image">',
            "<msg/>", "<appmsg />", "<sysmsg/>", "<msg><revokemsg>partial",
            "&lt;sysmsg&gt;ignored&lt;/sysmsg&gt;", "<msg><title><![CDATA[<raw/>]]></title></msg>",
            '<!DOCTYPE msg [<!ENTITY a "ignored">]><msg><title>&a;</title></msg>',
        ]:
            with self.subTest(text=text):
                self.assertEqual(clean_message(text), "")


class InboxTests(unittest.TestCase):
    def test_success_and_partial(self):
        report = {"collector":"chat","status":"ok","events_emitted":6,
                  "created":3,"updated":1,"existing":2,"skipped_errors":0,"message":"do-not-echo"}
        response = summary({"report":report})
        self.assertEqual(response["status"], "ok")
        self.assertEqual(response["ingest"], {"created":3,"updated":1,"existing":2})
        self.assertNotIn("do-not-echo", json.dumps(response))
        for change in ({"status":"unconfigured"},{"status":"degraded"},{"skipped_errors":2},
                       {"errors":["private-file.txt"]},{"spooled":1},{"status":"error"}):
            partial = summary({"report":dict(report, **change)})
            self.assertNotEqual(partial["status"], "ok")
            self.assertNotIn("private-file",json.dumps(partial))
            self.assertNotIn("do-not-echo",json.dumps(partial))

    def test_short_or_impossible_receipts_cannot_succeed(self):
        receipt = {"collector": "chat", "status": "ok", "created": 1, "updated": 0, "existing": 0,
                   "events_emitted": 2, "deleted_skipped": 1}
        self.assertEqual(summary({"report": receipt})["status"], "ok")
        for field in ("created", "updated", "existing", "events_emitted", "deleted_skipped"):
            broken = dict(receipt)
            del broken[field]
            self.assertNotEqual(summary({"report": broken})["status"], "ok")
        for field, n in (("created", 3), ("deleted_skipped", -1), ("events_emitted", True)):
            self.assertNotEqual(summary({"report": dict(receipt, **{field: n})})["status"], "ok")

    def test_recall_has_no_message_payload_and_does_not_match_multiline_prose(self):
        for msg in ('“Participant”撤回了一条消息', '你撤回了一条消息 重新编辑', 'You recalled a message'):
            result = normalize_export_message(msg)
            self.assertTrue(result["recalled"])
            self.assertEqual(result["text"], "")
        for msg in ("first line\nYou recalled a message", "第一行&#10;你撤回了一条消息"):
            result = normalize_export_message(msg)
            self.assertFalse(result["recalled"])
            self.assertIn("\n", result["text"])

    def test_export_prefers_unique_message_references_and_omits_linked_excerpt(self):
        notice = "<sysmsg><revokemsg><messageId>100</messageId>{}</revokemsg></sysmsg>"
        reply = "<msg><appmsg><title>Reply</title><refermsg><messageId>100</messageId>" \
                "<content>WithheldMarker</content></refermsg></appmsg></msg>"
        self.assertEqual(normalize_export_message(notice.format(""))["recalled_source_id"], "100")
        for other in ("<otherId>200</otherId>", "<svrid>0</svrid>", "<newmsgid>a/b</newmsgid>"):
            self.assertNotIn("recalled_source_id", normalize_export_message(notice.format(other)))
        normalized = normalize_export_message(reply)
        self.assertEqual(normalized["reply_to_id"], "100")
        self.assertNotIn("WithheldMarker", json.dumps(normalized))
        invalid = normalize_export_message(notice.format("").replace("messageId", "actorId"))
        self.assertNotIn("recalled_source_id", invalid)

    def test_conflicting_references_cannot_target_a_message_or_echo_a_quote(self):
        notice = ("<sysmsg><revokemsg><messageId>100</messageId></revokemsg>"
                  "<wrapper><revokemsg><messageId>200</messageId></revokemsg></wrapper></sysmsg>")
        self.assertNotIn("recalled_source_id", normalize_export_message(notice))
        for extra in ("<svrid>200</svrid>", "</refermsg><refermsg><messageId>200</messageId>"):
            card = ("<msg><appmsg><title>Reply</title><refermsg><messageId>100</messageId>"
                    f"{extra}<content>WithheldMarker</content></refermsg></appmsg></msg>")
            result = normalize_export_message(card)
            self.assertNotIn("reply_to_id", result)
            self.assertNotIn("WithheldMarker", json.dumps(result))

    def test_oversized_export_and_invalid_endpoint_fail_without_echo(self):
        script = str(Path(__file__).with_name("sync_inbox.py"))
        for args, payload in ((["--normalize-export"], b"private-marker" + b"x" * 1048576),
                              (["--endpoint", "http://localhost:private-marker"], b""),
                              (["--endpoint", "https://private-marker@example.org"], b"")):
            run = subprocess.run([sys.executable, script, *args], input=payload, capture_output=True, check=False, timeout=5)
            self.assertEqual(run.returncode, 2)
            self.assertNotIn(b"private-marker", run.stdout + run.stderr)
            self.assertNotIn(b"Traceback", run.stderr)

    def test_invalid_reply(self):
        for item in (None, {}, {"status":"ok"}, {"report":[]}, {"report":{"status":"ok","collector":"other"}},
                     {"report":{"status":"ok","collector":"chat","created":True}},
                     {"report":{"status":"ok","collector":"chat","created":-1}},
                     {"report":{"status":"ok","collector":"chat","updated":"x"}}):
            self.assertEqual(summary(item)["status"], "error")

    def test_parse_message_metadata_reply_recall_and_attachments(self):
        reply_xml = (
            "<msg><appmsg><type>57</type><title>好的，周四前发你</title>"
            "<appattach><totallen>0</totallen><fileext/></appattach>"
            "<refermsg><svrid>99887766</svrid><displayname>Alice</displayname>"
            "<content>请把评审文档发一下</content></refermsg></appmsg></msg>"
        )
        rm = parse_message_metadata(reply_xml)
        self.assertTrue(rm["is_reply"])
        self.assertFalse(rm["recalled"])
        self.assertEqual(rm["attachments"], [])
        self.assertEqual(rm["reply_to_id"], "99887766")
        self.assertEqual(rm["reply_to_sender"], "Alice")
        self.assertNotIn("reply_to_preview", rm)

        revoke_xml = '<sysmsg type="revokemsg"><revokemsg><newmsgid>112233</newmsgid><replacemsg>你撤回了一条消息</replacemsg></revokemsg></sysmsg>'
        rv = parse_message_metadata(revoke_xml)
        self.assertTrue(rv["recalled"])
        self.assertEqual(rv["recalled_source_id"], "112233")
        self.assertEqual(clean_message(revoke_xml), "")

        plain_rv = parse_message_metadata("“Alice”撤回了一条消息")
        self.assertTrue(plain_rv["recalled"])
        self.assertEqual(plain_rv["recall_actor"], "Alice")

        file_xml = (
            "<msg><appmsg><type>6</type><title>folder/spec_v3.pdf</title>"
            "<appattach><totallen>2457600</totallen><fileext>pdf</fileext></appattach></appmsg></msg>"
        )
        fm = parse_message_metadata(file_xml)
        self.assertEqual(len(fm["attachments"]), 1)
        self.assertEqual(fm["attachments"][0]["name"], "spec_v3.pdf")
        self.assertEqual(fm["attachments"][0]["ext"], "pdf")
        self.assertEqual(fm["attachments"][0]["byte_size"], 2457600)

        # End-to-end integration: normalize_export_message & CLI `--normalize-export` wiring
        norm = normalize_export_message(reply_xml)
        self.assertEqual(norm["text"], "好的，周四前发你")
        self.assertTrue(norm["is_reply"])
        self.assertEqual(norm["reply_to_id"], "99887766")
        self.assertEqual(norm["attachments"], [])

        script_path = Path(__file__).resolve().parent / "sync_inbox.py"
        proc = subprocess.run(
            [sys.executable, str(script_path), "--normalize-export"],
            input=file_xml.encode("utf-8"),
            capture_output=True,
            check=True,
            timeout=10,
        )
        cli_out = json.loads(proc.stdout.decode("utf-8"))
        self.assertEqual(cli_out["text"], "folder/spec_v3.pdf")
        self.assertEqual(cli_out["attachments"][0]["name"], "spec_v3.pdf")
        self.assertEqual(cli_out["attachments"][0]["byte_size"], 2457600)


class ConfigMigrationTests(unittest.TestCase):
    def _assert_fail_closed(self, cfg: dict) -> None:
        self.assertEqual(cfg, fail_closed_plugin_config())
        self.assertEqual(cfg["allow_sessions"], [])
        self.assertEqual(cfg["ambient_watch_titles"], [])
        self.assertEqual(cfg["default_allowed_tier"], "local_only")
        for flag in (
            "ambient_ocr_enabled",
            "ocr_capture_all_local_only",
            "ambient_notif_enabled",
            "notif_capture_all_local_only",
            "capture_moments_enabled",
            "capture_articles_enabled",
            "articles_default_shareable",
            "capture_favorites_enabled",
            "capture_channels_enabled",
            "capture_miniprogram_enabled",
        ):
            self.assertFalse(cfg[flag], flag)

    def test_fresh_install_returns_defaults_without_creating_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            cfg = load_plugin_config(root)
            self.assertEqual(cfg, default_plugin_config())
            self.assertFalse((root / CANONICAL_CONFIG_RELPATH).exists())
            self.assertFalse((root / LEGACY_CONFIG_RELPATH).exists())

    def test_canonical_path_loaded_and_preferred_over_legacy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            canonical = root / CANONICAL_CONFIG_RELPATH
            legacy = root / LEGACY_CONFIG_RELPATH
            canonical.parent.mkdir(parents=True)
            legacy.parent.mkdir(parents=True)
            canonical_payload = {
                "ambient_ocr_enabled": True,
                "ocr_capture_all_local_only": False,
                "ambient_watch_titles": ["Canonical Room"],
                "allow_sessions": ["wx_amb_canon"],
                "default_allowed_tier": "redacted",
                "session_tiers": {"wx_amb_canon": "shareable"},
                "project_map": {"wx_amb_canon": "proj-alpha"},
            }
            legacy_payload = {
                "ambient_ocr_enabled": False,
                "ocr_capture_all_local_only": True,
                "ambient_watch_titles": ["Legacy Room"],
                "allow_sessions": ["wx_amb_legacy"],
            }
            canonical.write_text(json.dumps(canonical_payload), encoding="utf-8")
            legacy.write_text(json.dumps(legacy_payload), encoding="utf-8")

            cfg = load_plugin_config(root)
            self.assertEqual(cfg["ambient_watch_titles"], ["Canonical Room"])
            self.assertEqual(cfg["allow_sessions"], ["wx_amb_canon"])
            self.assertEqual(cfg["default_allowed_tier"], "redacted")
            self.assertEqual(cfg["session_tiers"], {"wx_amb_canon": "shareable"})
            self.assertEqual(cfg["project_map"], {"wx_amb_canon": "proj-alpha"})
            self.assertTrue(cfg["ambient_ocr_enabled"])
            self.assertFalse(cfg["ocr_capture_all_local_only"])
            # Neither file is clobbered.
            self.assertEqual(json.loads(canonical.read_text(encoding="utf-8")), canonical_payload)
            self.assertEqual(json.loads(legacy.read_text(encoding="utf-8")), legacy_payload)

    def test_legacy_config_migrates_atomically_without_removing_legacy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            canonical = root / CANONICAL_CONFIG_RELPATH
            legacy = root / LEGACY_CONFIG_RELPATH
            legacy.parent.mkdir(parents=True)
            legacy_raw = json.dumps(
                {
                    "ambient_ocr_enabled": True,
                    "ambient_notif_enabled": False,
                    "ambient_watch_titles": ["Orchard Room"],
                    "ambient_exclude_titles": ["Noise Room"],
                    "allow_sessions": ["wx_amb_111111111111"],
                    "session_tiers": {"wx_amb_111111111111": "redacted"},
                    "session_aliases": {"wx_amb_old": "wx_amb_111111111111"},
                    "session_display_names": {"wx_amb_111111111111": "Orchard"},
                    "watch_dirs": ["~/Exports"],
                },
                ensure_ascii=False,
            )
            legacy.write_text(legacy_raw, encoding="utf-8")

            cfg = load_plugin_config(root)
            self.assertEqual(cfg["ambient_watch_titles"], ["Orchard Room"])
            self.assertEqual(cfg["ambient_exclude_titles"], ["Noise Room"])
            self.assertEqual(cfg["allow_sessions"], ["wx_amb_111111111111"])
            self.assertFalse(cfg["ambient_notif_enabled"])
            self.assertTrue(canonical.is_file())
            self.assertFalse(canonical.is_symlink())
            self.assertEqual(canonical.read_text(encoding="utf-8"), legacy_raw)
            self.assertEqual(stat.S_IMODE(canonical.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(canonical.parent.stat().st_mode), 0o700)
            # Legacy file remains untouched for backward compatibility.
            self.assertTrue(legacy.is_file())
            self.assertEqual(legacy.read_text(encoding="utf-8"), legacy_raw)
            # No leftover temp files in plugin_configs/.
            self.assertEqual(list(canonical.parent.iterdir()), [canonical])

            # Editing legacy after migration does NOT override canonical.
            legacy.write_text(json.dumps({"allow_sessions": ["wx_amb_override"]}), encoding="utf-8")
            reloaded = load_plugin_config(root)
            self.assertEqual(reloaded["allow_sessions"], ["wx_amb_111111111111"])

    def test_malformed_and_non_list_allowlist_fail_closed_without_migration(self):
        bad_payloads = [
            "{",
            "[]",
            '"not-an-object"',
            "123",
            "null",
            '{"allow_sessions": "wx_amb_1"}',
            '{"allow_sessions": 42}',
            '{"allow_sessions": true}',
            '{"allow_sessions": null}',
            '{"allow_sessions": {"wx_amb_1": true}}',
            '{"allow_sessions": [1, 2]}',
            '{"allow_sessions": ["wx_amb_1", 2]}',
            '{"allow_sessions": [true]}',
            '{"ambient_watch_titles": "Orchard Room"}',
            '{"ambient_exclude_titles": {"bad": 1}}',
            '{"self_names": 123}',
            '{"watch_dirs": "/tmp/exports"}',
            '{"ambient_ocr_enabled": 1}',
            '{"ocr_capture_all_local_only": "true"}',
            '{"default_allowed_tier": "public"}',
            '{"default_allowed_tier": true}',
            '{"session_tiers": {"a": "invalid"}}',
            '{"session_tiers": {"a": false}}',
            '{"project_map": ["not-a-dict"]}',
            '{"session_aliases": {"a": 123}}',
            '{"ambient_ocr_enabled": true, "extra": NaN}',
        ]
        for payload in bad_payloads:
            with self.subTest(target="legacy", payload=payload), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                legacy = root / LEGACY_CONFIG_RELPATH
                legacy.parent.mkdir(parents=True)
                legacy.write_text(payload, encoding="utf-8")
                self._assert_fail_closed(load_plugin_config(root))
                # Must never create canonical from malformed legacy config.
                self.assertFalse((root / CANONICAL_CONFIG_RELPATH).exists())

            with self.subTest(target="canonical", payload=payload), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                canonical = root / CANONICAL_CONFIG_RELPATH
                canonical.parent.mkdir(parents=True)
                canonical.write_text(payload, encoding="utf-8")
                self._assert_fail_closed(load_plugin_config(root))

        self.assertFalse(validate_plugin_config(["not", "a", "dict"]))
        self.assertFalse(validate_plugin_config({"allow_sessions": "string-not-list"}))

    def test_corrupt_canonical_fails_closed_without_falling_back_to_valid_legacy(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            canonical = root / CANONICAL_CONFIG_RELPATH
            legacy = root / LEGACY_CONFIG_RELPATH
            canonical.parent.mkdir(parents=True)
            legacy.parent.mkdir(parents=True)
            canonical.write_text('{"allow_sessions": "bad-non-list"}', encoding="utf-8")
            legacy.write_text(
                json.dumps({"allow_sessions": ["wx_amb_legacy"], "ocr_capture_all_local_only": True}),
                encoding="utf-8",
            )
            self._assert_fail_closed(load_plugin_config(root))
            # Corrupt canonical must NOT be overwritten by legacy.
            self.assertEqual(canonical.read_text(encoding="utf-8"), '{"allow_sessions": "bad-non-list"}')

    def test_symlinks_and_oversized_files_fail_closed_without_migration(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            outside = base / "outside.json"
            outside.write_text(json.dumps({"allow_sessions": ["wx_amb_secret"]}), encoding="utf-8")

            # 1. Symlinked canonical file
            root1 = base / "r1"
            (root1 / "plugin_configs").mkdir(parents=True)
            (root1 / CANONICAL_CONFIG_RELPATH).symlink_to(outside)
            self._assert_fail_closed(load_plugin_config(root1))

            # 2. Symlinked plugin_configs dir with valid legacy file -> fails closed, does NOT write outside
            root2 = base / "r2"
            outside_dir = base / "outside_dir"
            outside_dir.mkdir()
            root2.mkdir()
            (root2 / "plugin_configs").symlink_to(outside_dir)
            legacy2 = root2 / LEGACY_CONFIG_RELPATH
            legacy2.parent.mkdir(parents=True)
            legacy2.write_text(json.dumps({"allow_sessions": ["wx_amb_ok"]}), encoding="utf-8")
            self._assert_fail_closed(load_plugin_config(root2))
            self.assertEqual(list(outside_dir.iterdir()), [])

            # 3. Symlinked legacy file
            root3 = base / "r3"
            (root3 / "inbox" / "chat").mkdir(parents=True)
            (root3 / LEGACY_CONFIG_RELPATH).symlink_to(outside)
            self._assert_fail_closed(load_plugin_config(root3))
            self.assertFalse((root3 / CANONICAL_CONFIG_RELPATH).exists())

            # 4. Symlinked legacy parent directory
            root4 = base / "r4"
            (root4 / "inbox").mkdir(parents=True)
            outside_chat = base / "outside_chat"
            outside_chat.mkdir()
            (outside_chat / "chat_allowlist.json").write_text(
                json.dumps({"allow_sessions": ["wx_amb_ok"]}), encoding="utf-8"
            )
            (root4 / "inbox" / "chat").symlink_to(outside_chat)
            self._assert_fail_closed(load_plugin_config(root4))
            self.assertFalse((root4 / CANONICAL_CONFIG_RELPATH).exists())

            # 5. Oversized file (> 4 MiB)
            root5 = base / "r5"
            canonical5 = root5 / CANONICAL_CONFIG_RELPATH
            canonical5.parent.mkdir(parents=True)
            canonical5.write_bytes(b" " * (MAX_CONFIG_BYTES + 1))
            self._assert_fail_closed(load_plugin_config(root5))

    def test_manifest_conforms_strictly_to_plugin_configs_rule_without_legacy_exception(self):
        manifest_path = Path(__file__).resolve().parent.parent / "manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["version"], "0.4.12")
        cfg = manifest["config_file"]
        self.assertEqual(cfg, CANONICAL_CONFIG_RELPATH)
        self.assertEqual(cfg, f"plugin_configs/{manifest['id']}.json")
        # Mirror context-instrumentality-project's strict _check_config_file rule WITHOUT legacy allowlist.
        self.assertNotIn("\x00", cfg)
        self.assertNotIn("\\", cfg)
        parts = cfg.split("/")
        p = Path(cfg)
        self.assertFalse(p.is_absolute())
        self.assertFalse(any(part in {"", ".", ".."} for part in parts))
        self.assertFalse(any(part in {"", ".", ".."} for part in p.parts))
        self.assertGreaterEqual(len(parts), 2)
        self.assertEqual(parts[0], "plugin_configs")
        self.assertNotEqual(cfg, LEGACY_CONFIG_RELPATH)


class _LoopbackWorkbenchStub:
    """Ephemeral stdlib 127.0.0.1 HTTP server recording /api/channels/sync requests."""

    def __init__(self, report: dict | None = None, *, status_code: int = 200) -> None:
        self.report = report or {
            "collector": "chat",
            "status": "ok",
            "created": 3,
            "updated": 0,
            "existing": 1,
            "events_emitted": 4,
            "skipped_errors": 0,
            "deleted_skipped": 0,
        }
        self.status_code = status_code
        self.requests: list[tuple[str, dict]] = []
        self._server: http.server.ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.url = ""

    def __enter__(self):
        parent = self

        class _Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length > 0 else b"{}"
                parent.requests.append((self.path, json.loads(raw.decode("utf-8"))))
                body = json.dumps({"report": parent.report}).encode("utf-8")
                self.send_response(parent.status_code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format: str, *args) -> None:
                return

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        port = self._server.server_address[1]
        self.url = f"http://127.0.0.1:{port}"
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
        if self._thread is not None:
            self._thread.join(timeout=5.0)


class ArchiveSyncPreflightAndLoopbackTests(unittest.TestCase):
    def _run_cli(
        self,
        endpoint: str,
        *,
        data_dir: Path | str | None = None,
        fake_home: Path | None = None,
        use_env_data_dir: bool = False,
    ) -> tuple[int, dict, str, str]:
        script = str(Path(__file__).with_name("sync_inbox.py"))
        cmd = [sys.executable, "-IB", script, "--endpoint", endpoint]
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "LANG": "C.UTF-8",
            "PYTHONNOUSERSITE": "1",
        }
        if fake_home is not None:
            env["HOME"] = str(fake_home)
        if data_dir is not None:
            if use_env_data_dir:
                env["RAW_MEMORY_DATA_DIR"] = str(data_dir)
            else:
                cmd.extend(["--data-dir", str(data_dir)])
        proc = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=10, check=False)
        parsed = json.loads(proc.stdout.strip()) if proc.stdout.strip() else {}
        return proc.returncode, parsed, proc.stdout, proc.stderr

    def test_load_plugin_config_default_flags_unchanged(self):
        sig = inspect.signature(load_plugin_config)
        self.assertIn("migrate", sig.parameters)
        self.assertIs(sig.parameters["migrate"].default, True)
        self.assertEqual(sig.parameters["migrate"].kind, inspect.Parameter.KEYWORD_ONLY)

    def test_sync_omits_since_days_and_fresh_install_succeeds(self):
        with tempfile.TemporaryDirectory() as tmp, _LoopbackWorkbenchStub() as wb:
            root = Path(tmp) / "hub"
            root.mkdir()
            fake_home = Path(tmp) / "home"
            fake_home.mkdir()
            rc, out, _raw_out, err = self._run_cli(wb.url, data_dir=root, fake_home=fake_home)
            self.assertEqual(rc, 0, err)
            self.assertEqual(err, "")
            self.assertEqual(out, {"status": "ok", "ingest": {"created": 3, "updated": 0, "existing": 1}})
            self.assertEqual(wb.requests, [("/api/channels/sync", {"collector": "chat"})])
            self.assertNotIn("since_days", wb.requests[0][1])
            self.assertFalse((root / LEGACY_CONFIG_RELPATH).exists())

    def test_legacy_migration_and_aligned_config_sync_without_mutating_legacy(self):
        with tempfile.TemporaryDirectory() as tmp, _LoopbackWorkbenchStub() as wb:
            root = Path(tmp) / "hub"
            fake_home = Path(tmp) / "home"
            watch_dir = fake_home / "SynExports"
            watch_dir.mkdir(parents=True)
            legacy = root / LEGACY_CONFIG_RELPATH
            legacy.parent.mkdir(parents=True)
            legacy_payload = json.dumps(
                {
                    "watch_dirs": ["~/SynExports"],
                    "self_names": ["SynOwnerAlpha"],
                    "exclude_sessions": ["syn_private_room"],
                    "ocr_capture_all": False,
                },
                ensure_ascii=False,
            )
            legacy.write_text(legacy_payload, encoding="utf-8")

            rc, out, _raw_out, err = self._run_cli(wb.url, data_dir=root, fake_home=fake_home)
            self.assertEqual(rc, 0, err)
            self.assertEqual(out["status"], "ok")
            self.assertEqual(wb.requests, [("/api/channels/sync", {"collector": "chat"})])
            self.assertTrue((root / CANONICAL_CONFIG_RELPATH).is_file())
            self.assertEqual(legacy.read_text(encoding="utf-8"), legacy_payload)

            # Stricter Workbench exclusion added to legacy + unrelated canonical toggle still align cleanly.
            canonical = root / CANONICAL_CONFIG_RELPATH
            canonical_data = json.loads(canonical.read_text(encoding="utf-8"))
            canonical_data["ambient_ocr_enabled"] = False
            canonical_data["watch_dirs"] = [str(watch_dir) + "/"]
            canonical_data["self_names"] = ["synowneralpha"]
            canonical.write_text(json.dumps(canonical_data), encoding="utf-8")
            legacy_updated = json.loads(legacy_payload)
            legacy_updated["exclude_sessions"] = ["syn_private_room", "syn_extra_wb_excluded"]
            legacy.write_text(json.dumps(legacy_updated), encoding="utf-8")

            rc2, out2, _raw_out2, err2 = self._run_cli(wb.url, data_dir=root, fake_home=fake_home)
            self.assertEqual(rc2, 0, err2)
            self.assertEqual(out2["status"], "ok")
            self.assertEqual(len(wb.requests), 2)

    def test_drift_fails_clearly_before_posting_sync_and_never_writes_legacy(self):
        cases = [
            (
                "watch_dirs_changed",
                {"watch_dirs": ["{new_dir}"], "self_names": ["SynMe"]},
                {"watch_dirs": ["{old_dir}"], "self_names": ["SynMe"]},
            ),
            (
                "watch_dirs_removed_in_canonical",
                {"watch_dirs": []},
                {"watch_dirs": ["{old_dir}"]},
            ),
            (
                "watch_dirs_canonical_only_no_legacy",
                {"watch_dirs": ["{new_dir}"]},
                None,
            ),
            (
                "self_names_changed",
                {"watch_dirs": ["{old_dir}"], "self_names": ["SynCanonOwner"]},
                {"watch_dirs": ["{old_dir}"], "self_names": ["SynLegacyOwner"]},
            ),
            (
                "self_names_canonical_only_no_legacy",
                {"self_names": ["SynCanonOwner"]},
                None,
            ),
            (
                "canonical_exclusion_missing_in_legacy",
                {"watch_dirs": ["{old_dir}"], "exclude_sessions": ["syn_secret_room"]},
                {"watch_dirs": ["{old_dir}"], "exclude_sessions": []},
            ),
            (
                "canonical_session_tier_stricter_than_legacy",
                {"watch_dirs": ["{old_dir}"], "session_tiers": {"syn_secret_room": "local_only"}},
                {"watch_dirs": ["{old_dir}"], "session_tiers": {}},
            ),
            (
                "canonical_default_tier_stricter_than_legacy",
                {"default_allowed_tier": "local_only"},
                {"default_allowed_tier": "shareable"},
            ),
        ]
        for label, canon_tpl, legacy_tpl in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as tmp, _LoopbackWorkbenchStub() as wb:
                root = Path(tmp) / "hub"
                fake_home = Path(tmp) / "home"
                old_dir = Path(tmp) / "private-old-marker"
                new_dir = Path(tmp) / "private-new-marker"
                for d in (root, fake_home, old_dir, new_dir):
                    d.mkdir(parents=True)

                def _sub(obj: dict, old_dir=old_dir, new_dir=new_dir) -> dict:
                    raw = json.dumps(obj).replace("{old_dir}", str(old_dir)).replace("{new_dir}", str(new_dir))
                    return json.loads(raw)

                canonical = root / CANONICAL_CONFIG_RELPATH
                canonical.parent.mkdir(parents=True)
                canonical.write_text(json.dumps(_sub(canon_tpl)), encoding="utf-8")

                legacy = root / LEGACY_CONFIG_RELPATH
                legacy_before = None
                if legacy_tpl is not None:
                    legacy.parent.mkdir(parents=True)
                    legacy_before = json.dumps(_sub(legacy_tpl))
                    legacy.write_text(legacy_before, encoding="utf-8")

                rc, out, raw_out, err = self._run_cli(wb.url, data_dir=root, fake_home=fake_home)
                self.assertEqual(rc, 0, err)
                self.assertEqual(err, "")
                self.assertEqual(out["status"], "error")
                self.assertTrue(out.get("notes"))
                # Must fail BEFORE posting sync to old directories.
                self.assertEqual(wb.requests, [])
                # Must never create or modify legacy chat_allowlist.json.
                if legacy_before is None:
                    self.assertFalse(legacy.exists())
                else:
                    self.assertEqual(legacy.read_text(encoding="utf-8"), legacy_before)
                # Must never leak paths, aliases, or private markers.
                for sensitive in ("private-old-marker", "private-new-marker", "SynCanonOwner", "syn_secret_room"):
                    self.assertNotIn(sensitive, raw_out + err)

    def test_invalid_configs_fail_closed_before_posting_sync(self):
        with tempfile.TemporaryDirectory() as tmp, _LoopbackWorkbenchStub() as wb:
            fake_home = Path(tmp) / "home"
            fake_home.mkdir()

            # 1. Corrupt canonical with valid legacy
            r1 = Path(tmp) / "r1"
            (r1 / "plugin_configs").mkdir(parents=True)
            (r1 / CANONICAL_CONFIG_RELPATH).write_text('{"watch_dirs": "bad-private-marker"}', encoding="utf-8")
            (r1 / "inbox" / "chat").mkdir(parents=True)
            (r1 / LEGACY_CONFIG_RELPATH).write_text('{"watch_dirs": []}', encoding="utf-8")
            rc1, out1, raw1, err1 = self._run_cli(wb.url, data_dir=r1, fake_home=fake_home)
            self.assertEqual((rc1, out1["status"], wb.requests), (0, "error", []))
            self.assertNotIn("bad-private-marker", raw1 + err1)

            # 2. Corrupt legacy with valid canonical
            r2 = Path(tmp) / "r2"
            (r2 / "plugin_configs").mkdir(parents=True)
            (r2 / CANONICAL_CONFIG_RELPATH).write_text('{"watch_dirs": []}', encoding="utf-8")
            (r2 / "inbox" / "chat").mkdir(parents=True)
            (r2 / LEGACY_CONFIG_RELPATH).write_text('{"exclude_sessions": "not-a-list"}', encoding="utf-8")
            rc2, out2, _raw2, _err2 = self._run_cli(wb.url, data_dir=r2, fake_home=fake_home)
            self.assertEqual((rc2, out2["status"], wb.requests), (0, "error", []))

            # 3. Missing data_dir passed via --data-dir
            missing_root = Path(tmp) / "does-not-exist-marker"
            rc3, out3, raw3, err3 = self._run_cli(wb.url, data_dir=missing_root, fake_home=fake_home)
            self.assertEqual((rc3, out3["status"], wb.requests), (0, "error", []))
            self.assertNotIn("does-not-exist-marker", raw3 + err3)

            # 4. Symlinked data_dir
            real_root = Path(tmp) / "real_root"
            real_root.mkdir()
            link_root = Path(tmp) / "link_root"
            link_root.symlink_to(real_root)
            rc4, out4, _raw4, _err4 = self._run_cli(wb.url, data_dir=link_root, fake_home=fake_home)
            self.assertEqual((rc4, out4["status"], wb.requests), (0, "error", []))

            # 5. Symlinked inbox/chat directory
            r5 = Path(tmp) / "r5"
            (r5 / "inbox").mkdir(parents=True)
            outside = Path(tmp) / "outside_inbox"
            outside.mkdir()
            (r5 / "inbox" / "chat").symlink_to(outside)
            rc5, out5, _raw5, _err5 = self._run_cli(wb.url, data_dir=r5, fake_home=fake_home)
            self.assertEqual((rc5, out5["status"], wb.requests), (0, "error", []))

    def test_missing_or_unsafe_watch_dir_reports_degraded_without_disabling_accessible_inbox(self):
        with tempfile.TemporaryDirectory() as tmp, _LoopbackWorkbenchStub() as wb:
            root = Path(tmp) / "hub"
            fake_home = Path(tmp) / "home"
            ok_dir = Path(tmp) / "accessible_dir"
            missing_dir = Path(tmp) / "missing-secret-dir-name"
            symlink_target = Path(tmp) / "symlink_target"
            symlink_dir = Path(tmp) / "symlink-secret-dir-name"
            regular_file = Path(tmp) / "file-not-dir-name"
            for d in (root, fake_home, ok_dir, symlink_target):
                d.mkdir(parents=True)
            symlink_dir.symlink_to(symlink_target)
            regular_file.write_text("not-a-dir", encoding="utf-8")

            # Duplicate missing paths collapse to 1; symlink + regular file + relative path add 3 -> total 4.
            cfg = {
                "watch_dirs": [
                    str(ok_dir),
                    str(missing_dir),
                    str(missing_dir) + "/",
                    str(symlink_dir),
                    str(regular_file),
                    "relative_watch_dir",
                ]
            }
            for rel in (CANONICAL_CONFIG_RELPATH, LEGACY_CONFIG_RELPATH):
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(json.dumps(cfg), encoding="utf-8")

            scope = inspect_inbox_sync_scope(root, migrate=False)
            self.assertEqual(scope, {"ok": True, "reason": "ok", "unavailable_watch_dirs": 4})

            rc, out, raw_out, err = self._run_cli(wb.url, data_dir=root, fake_home=fake_home, use_env_data_dir=True)
            self.assertEqual(rc, 0, err)
            self.assertEqual(err, "")
            # Still posted sync so accessible inbox and accessible sibling directory were NOT disabled.
            self.assertEqual(wb.requests, [("/api/channels/sync", {"collector": "chat"})])
            self.assertEqual(out["status"], "degraded")
            self.assertEqual(out["ingest"], {"created": 3, "updated": 0, "existing": 1})
            self.assertIn("4", out["notes"][0])
            for secret in ("missing-secret-dir-name", "symlink-secret-dir-name", "file-not-dir-name", "relative_watch_dir"):
                self.assertNotIn(secret, raw_out + err)

    def test_summary_missing_watch_dir_preserves_error_and_degrades_ok_or_unconfigured(self):
        ok_report = {
            "collector": "chat",
            "status": "ok",
            "created": 2,
            "updated": 0,
            "existing": 1,
            "events_emitted": 3,
        }
        degraded = summary({"report": ok_report}, unavailable_watch_dirs=1)
        self.assertEqual(degraded["status"], "degraded")
        self.assertEqual(degraded["ingest"], {"created": 2, "updated": 0, "existing": 1})
        self.assertEqual(len(degraded["notes"]), 1)

        unconf = summary({"report": {**ok_report, "status": "unconfigured"}}, unavailable_watch_dirs=2)
        self.assertEqual(unconf["status"], "degraded")
        self.assertEqual(len(unconf["notes"]), 1)
        self.assertIn("2", unconf["notes"][0])

        errored = summary({"report": {**ok_report, "status": "error"}}, unavailable_watch_dirs=1)
        self.assertEqual(errored["status"], "error")
        self.assertEqual(len(errored["notes"]), 2)
