import XCTest
@testable import WeChatConnectorHelper

final class WeChatTextTests: XCTestCase {
    func testEntityDecodingIsSinglePassAndPrecedesCleanup() {
        let raw = "&amp;&lt;&gt;&quot;&#39;&apos; &#20013;&#x1F44D;&#X1F602; &amp;gt; &unknown; &#x200B;&#65533;&#xE123;"
        XCTAssertEqual(WeChatText.sanitize(raw, as: .body), "&<>\"'' 中👍😂 &gt; &unknown;")
        XCTAssertEqual(WeChatText.sanitize("&#xD800;&#1114112;A", as: .body), "A")
    }

    func testHiddenCharactersAndTitleWhitespace() {
        let hidden = "\u{FFFD}\u{FEFF}\u{E000}\u{F8FF}\u{200B}\u{200E}\u{200F}"
            + "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}"
        let controls = (0...31).compactMap(Unicode.Scalar.init).map(String.init).joined() + "\u{7F}"
        XCTAssertEqual(WeChatText.sanitize("A\(hidden)\(controls)B", as: .body), "A\t\nB")
        XCTAssertEqual(WeChatText.sanitize("A\(hidden)\(controls)B", as: .title), "A B")
        XCTAssertEqual(WeChatText.sanitize(" A\rB\n \t C&#13;D&nbsp;E　 F ", as: .title), "A B C D E F")
        XCTAssertEqual(WeChatText.sanitize("A\r\nB\tC", as: .body), "A\nB\tC")
    }

    func testJoinControlsSurviveLiteralAndEntityCleanup() {
        let joined = "👨‍👩‍👧‍👦 👩‍💻 A\u{200C}B"
        for field in [WeChatText.Field.body, .title, .ocr, .ocrTitle] {
            XCTAssertEqual(WeChatText.sanitize(joined, as: field), joined)
            XCTAssertEqual(WeChatText.sanitize("👨‍👩‍👧‍👦 👩&#x200D;💻 A&#8204;B", as: field), joined)
        }
        XCTAssertNotEqual(EngineManager.normalizeMessageForDedup("👩‍💻"), EngineManager.normalizeMessageForDedup("👩💻"))
    }

    func testAccentsAndEmojiSurviveNonOCRCleanup() {
        XCTAssertEqual(WeChatText.sanitize("\u{301}中\u{302}!\u{301} cafe\u{301} 👍❤️😂", as: .body), "中! café 👍❤️😂")
        XCTAssertEqual(WeChatText.sanitize("文\u{308} 字", as: .title), "文 字")
        XCTAssertFalse(OCRQuality.accepts(WeChatText.sanitize("文\u{308} 字", as: .ocr)))
    }

    func testSymbolThresholdAndDividers() {
        for text in ["===", "----", "....", "____", "！！！", "— — —", "@!%?", "xy?!", "a!$%"] {
            XCTAssertFalse(OCRQuality.accepts(text), text)
        }
        for text in ["?!", "a!?", "abcdefghijk!?@%$&*/+", "好！！收到", "666", "👍👍👍👍", "❤️❤️❤️"] {
            XCTAssertTrue(OCRQuality.accepts(text), text)
        }
    }

    func testVerticalColumnThresholdIgnoresBlankLines() {
        XCTAssertFalse(OCRQuality.accepts("合成多行示例\n===\n合成多行示例"))
        XCTAssertFalse(OCRQuality.accepts("甲\n 乙 \n\n丙\n丁戊"))
        XCTAssertFalse(OCRQuality.accepts("1\n2\n3\n4\n5\n6\n7\naa\nbb\ncc"))
        XCTAssertTrue(OCRQuality.accepts("1\n2\n3"))
        XCTAssertTrue(OCRQuality.accepts("1\n2\n3\nab\ncd"))
    }

    func testDedupNormalizesCJKASCIIBoundarySpacingOnly() {
        let a = EngineManager.normalizeMessageForDedup("MSG-01 合成文本校验 2026")
        let b = EngineManager.normalizeMessageForDedup("MSG-01合成文本校验2026")
        let c = EngineManager.normalizeMessageForDedup("MSG-01 合成文本校验2026")
        XCTAssertEqual(a, b)
        XCTAssertEqual(b, c)
        XCTAssertEqual(
            EngineManager.normalizeMessageForDedup("API 返回 200"),
            EngineManager.normalizeMessageForDedup("API返回200")
        )
        XCTAssertNotEqual(
            EngineManager.normalizeMessageForDedup("foo bar"),
            EngineManager.normalizeMessageForDedup("foobar")
        )
        XCTAssertNotEqual(
            EngineManager.normalizeMessageForDedup("return x + 2"),
            EngineManager.normalizeMessageForDedup("return x+2")
        )
    }
}
