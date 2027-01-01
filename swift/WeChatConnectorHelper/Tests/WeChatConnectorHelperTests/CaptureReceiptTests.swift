import XCTest
@testable import WeChatConnectorHelper

final class CaptureReceiptTests: XCTestCase {
    private func banner(_ title: String, _ body: String, _ policy: ChatAmbientPolicy) -> [String: Any]? {
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory,
                                   baseURL: URL(string: "http://127.0.0.1")!)
        return NativeWeChatNotifSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
            .bannerEvent(lines: ["微信", title, body], policy: policy)
    }

    func testSingleLetterIsAllowedOnlyFromNotificationAndStillObeysPolicy() throws {
        var policy = ChatAmbientPolicy(notifCaptureAllLocalOnly: true)
        let captured = try XCTUnwrap(banner("Q", "请核对样本", policy))
        let privacy = try XCTUnwrap(captured["privacy"] as? [String: Any])
        XCTAssertEqual(privacy["tier"] as? String, "local_only")
        XCTAssertEqual(privacy["locked"] as? Bool, true)
        XCTAssertNil(policy.resolveSession(for: "Q", knownSessions: [], fromOCR: true))
        XCTAssertNotNil(banner("🦋", "请核对样本", policy))
        XCTAssertNil(policy.resolveSession(for: "🦋", knownSessions: [], fromOCR: true))
        XCTAssertNil(banner("🔔", "请核对样本", policy))
        policy.ambientExcludeTitles.insert("🦋")
        XCTAssertNil(banner("🦋", "请核对样本", policy))
        XCTAssertNil(banner("Q", "[图片]", policy))
        for invalid in ["…", "□", "5", " ", "微信", "服务通知", "https://example.invalid"] {
            XCTAssertNil(banner(invalid, "请核对样本", policy))
        }
        policy.ambientExcludeTitles.insert("q")
        XCTAssertNil(banner("Q", "请核对样本", policy))
        XCTAssertNil(banner("Q", "请核对样本", ChatAmbientPolicy()))
    }

    func testQuotedResponsesAreNotSendersOrDrafts() throws {
        let policy = ChatAmbientPolicy(notifCaptureAllLocalOnly: true)
        for raw in ["「样本甲：周末」\n再议", "回复 样本甲: 收到", "Reply to Sample: OK"] {
            let receipt = try XCTUnwrap(banner("测试房间",raw,policy))
            XCTAssertEqual(receipt["actor"] as? String,"测试房间")
            XCTAssertEqual((receipt["content"] as? [String: Any])?["text"] as? String,raw)
        }
        let row = try XCTUnwrap(banner("测试房间(5)", "[2条] [有人@我] 样本甲: 请看附件",policy))
        XCTAssertEqual(row["actor"] as? String, "样本甲")
        XCTAssertNil(banner("测试房间","[2条] [有人@我] [草稿]整理纪要",policy))
    }

    func testAuthenticationCodesAreSuppressedButOrdinaryDiscussionRemains() {
        let policy = ChatAmbientPolicy(notifCaptureAllLocalOnly: true)
        for body in ["登录验证码 123456，五分钟内有效", "OTP: 6429", "901 234 is your verification code", "验\u{200B}证码：１２３４"] {
            XCTAssertNil(banner("测试房间",body,policy))
        }
        XCTAssertNotNil(banner("测试房间","验证码输入框的颜色可以改一下。",policy))
        XCTAssertNotNil(banner("测试房间","今天到货 1200 份。",policy))
    }

    func testNoPlaceholderOrConcealedPreviewBecomesAMessage() {
        let policy = ChatAmbientPolicy(notifCaptureAllLocalOnly: true)
        for body in ["[语音]", "[文件]", "[表情]", "[Sticker]", "[视频通话]", "[Photo]", "收到一条新消息",
                     "你收到了一条新消息", "你有一条新消息", "New message", "[3条] 圆角: [动画表情]"] {
            XCTAssertNil(banner("测试房间", body, policy), body)
        }
        XCTAssertNotNil(banner("测试房间", "[文件]里有更新吗", policy))
        XCTAssertNotNil(banner("测试房间", "现在就可以。", policy))
    }
}
