"""Synthetic export fields and privacy-safe delivery receipts."""
import codecs
import json
import unittest

from sync_inbox import clean_message, decode_export, sanitize_text, summary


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

    def test_invalid_reply(self):
        for item in (None, {}, {"status":"ok"}, {"report":[]}, {"report":{"status":"ok","collector":"other"}},
                     {"report":{"status":"ok","collector":"chat","created":True}},
                     {"report":{"status":"ok","collector":"chat","created":-1}},
                     {"report":{"status":"ok","collector":"chat","updated":"x"}}):
            self.assertEqual(summary(item)["status"], "error")
