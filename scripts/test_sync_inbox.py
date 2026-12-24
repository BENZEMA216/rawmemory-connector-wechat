"""Synthetic export fields and privacy-safe delivery receipts."""
import codecs
import json
import subprocess
import sys
import unittest
from pathlib import Path

from sync_inbox import (
    clean_message,
    decode_export,
    normalize_export_message,
    parse_message_metadata,
    sanitize_text,
    summary,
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
            run = subprocess.run([sys.executable, script, *args], input=payload, capture_output=True, timeout=5)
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
