import AppKit
import Darwin
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Synthetic behavior tests for visibly opened Moments, built-in articles, and Favorites.
/// Uses only in-memory Vision observations, synthetic CGImage fixtures, and an ephemeral loopback HTTP server.
final class ReadingSurfacesTests: XCTestCase {
    private typealias Item = NativeWeChatOCRSensor.ObsItem
    private typealias Event = [String: Any]

    private func makeSensor(
        baseURL: URL = URL(string: "http://127.0.0.1:1")!,
        paused: @escaping () -> Bool = { false }
    ) -> (NativeWeChatOCRSensor, EngineManager, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-reading-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let engine = EngineManager(dataDir: dir, baseURL: baseURL)
        let sensor = NativeWeChatOCRSensor(engine: engine, isPaused: paused, onCaptureSummary: { _, _ in })
        return (sensor, engine, dir)
    }

    private func item(
        _ text: String,
        x: Double,
        y: Double,
        w: Double = 0.35,
        h: Double = 0.022,
        confidence: Float = 0.92,
        isGreen: Bool = false
    ) -> Item {
        Item(text: text, x: x, y: y, w: w, h: h, confidence: confidence, isGreen: isGreen)
    }

    // MARK: - Synthetic Loopback Server (IPv4 127.0.0.1 ephemeral port)

    private final class EphemeralLoopbackHub: @unchecked Sendable {
        struct ResponseSpec {
            let status: Int
            let body: String
        }

        private let listenFD: Int32
        let port: UInt16
        private let lock = NSLock()
        private var responses: [ResponseSpec]
        private var capturedBatches: [[[String: Any]]] = []
        private var stopped = false
        private let thread: Thread

        init(responses: [ResponseSpec]) throws {
            self.responses = responses
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            var boundAddr = sockaddr_in()
            var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &boundAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &boundLen)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: boundAddr.sin_port)
            self.thread = Thread()
            let t = Thread { [weak self] in self?.serveLoop() }
            t.start()
            _ = self.thread
        }

        var url: URL { URL(string: "http://127.0.0.1:\(port)")! }

        func snapshotBatches() -> [[[String: Any]]] {
            lock.withLock { capturedBatches }
        }

        func stop() {
            lock.withLock { stopped = true }
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        private func nextResponse(eventCount: Int) -> ResponseSpec {
            lock.withLock {
                if !responses.isEmpty {
                    return responses.removeFirst()
                }
                return ResponseSpec(status: 200, body: #"{"ok":true,"status":"ok","created":\#(eventCount),"existing":0}"#)
            }
        }

        private func serveLoop() {
            while true {
                let isStopped = lock.withLock { stopped }
                if isStopped { break }
                var clientAddr = sockaddr_in()
                var len = socklen_t(MemoryLayout<sockaddr_in>.size)
                let client = withUnsafeMutablePointer(to: &clientAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenFD, $0, &len)
                    }
                }
                if client < 0 { break }
                handleClient(client)
                Darwin.close(client)
            }
        }

        private func handleClient(_ fd: Int32) {
            var data = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            var contentLength: Int? = nil
            var headerEnd: Int? = nil
            let separator = Data("\r\n\r\n".utf8)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                data.append(buf, count: n)
                if headerEnd == nil, let range = data.range(of: separator) {
                    headerEnd = range.upperBound
                    let headerStr = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                    for line in headerStr.split(separator: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val)
                        }
                    }
                }
                if let end = headerEnd {
                    let expected = contentLength ?? 0
                    if data.count - end >= expected { break }
                }
            }
            var eventCount = 0
            if let end = headerEnd,
               let obj = try? JSONSerialization.jsonObject(with: Data(data[end...])) as? [String: Any],
               let events = obj["events"] as? [[String: Any]] {
                eventCount = events.count
                lock.withLock { capturedBatches.append(events) }
            }
            let spec = nextResponse(eventCount: eventCount)
            let bodyData = Data(spec.body.utf8)
            let reason = spec.status == 200 ? "OK" : "Service Unavailable"
            let header = "HTTP/1.1 \(spec.status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            let wire = Data(header.utf8) + bodyData
            wire.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                    if n <= 0 { break }
                    sent += n
                }
            }
        }
    }

    // MARK: - Synthetic CGImage Renderers (macOS WeChat 4.x Layouts)

    private func renderCanvas(
        width: Int = 1400,
        height: Int = 1000,
        bgGray: CGFloat = 0.98,
        sidebarWidth: Int = 0,
        sidebarGray: CGFloat = 0.92,
        draw: (CGContext, Int, Int) -> Void
    ) -> CGImage {
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(gray: bgGray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if sidebarWidth > 0 {
            ctx.setFillColor(gray: sidebarGray, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: sidebarWidth, height: height))
            ctx.setFillColor(gray: 0.78, alpha: 1)
            ctx.fill(CGRect(x: sidebarWidth, y: 0, width: 2, height: height))
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        draw(ctx, width, height)
        return ctx.makeImage()!
    }

    private func drawText(
        _ text: String,
        x: CGFloat,
        y: CGFloat,
        size: CGFloat = 24,
        weight: NSFont.Weight = .regular,
        color: NSColor = .black
    ) {
        (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight),
            .foregroundColor: color,
        ])
    }

    // MARK: - 1. Window Classification & No-Cross-Surface Guards

    func testWindowClassificationCoversStandaloneReadingSurfacesWithoutFalsePositives() {
        let (sensor, _, _) = makeSensor()

        // Standalone Favorites & Subscriptions windows
        for title in [
            "收藏", "Favorites", "收藏详情", "Favorite Details", "全部收藏", "All Favorites",
            "微信收藏", "WeChat Favorites", "收藏笔记", "Favorite Note", "收藏 - 年度清单",
            "Favorites - Reading List", "订阅号消息", "订阅号", "Subscriptions", "Subscription Accounts",
        ] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.xinWeChat", title: title),
                .favorites,
                "Expected .favorites for main-bundle title '\(title)'"
            )
        }

        // Built-in Articles in both WeChatAppEx and com.tencent.xinWeChat
        for title in ["", "微信", "端侧记忆架构解析", "如何配置 macOS 设置与权限"] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.flue.WeChatAppEx", title: title),
                .article,
                "Expected .article for WeChatAppEx title '\(title)'"
            )
        }
        for title in [
            "公众号", "看一看", "搜一搜", "网页", "微信浏览器", "Top Stories", "Official Accounts",
            "端侧记忆架构解析 - 微信", "Local Memory Design - WeChat", "公众号 - 技术周刊",
            "https://example.invalid/article/42", "mp.weixin.qq.com/s/fixture",
        ] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.xinWeChat", title: title),
                .article,
                "Expected .article for main-bundle title '\(title)'"
            )
        }

        // Moments standalone variants
        for title in ["朋友圈", "Moments", "朋友圈详情", "Moments Details", "朋友圈 - 微信", "Moments - WeChat"] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.xinWeChat", title: title),
                .moments,
                "Expected .moments for '\(title)'"
            )
        }

        // Must NOT misclassify legitimate group chats whose names merely contain surface nouns
        for chatTitle in ["大学朋友圈(18)", "项目收藏资料群(9)", "产品笔记讨论组(5)", "Orchard Room"] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.xinWeChat", title: chatTitle),
                .chat,
                "Legitimate chat '\(chatTitle)' must remain .chat"
            )
        }

        // Ignored utility windows and unapproved bundles stay strictly .ignore
        for ignored in ["设置", "偏好设置", "图片查看", "图片与视频", "文件预览", "微信登录", "语音通话", "视频通话", "Settings", "Preferences"] {
            XCTAssertEqual(
                sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.xinWeChat", title: ignored),
                .ignore,
                "Utility window '\(ignored)' must be ignored"
            )
        }
        XCTAssertEqual(sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.flue.WeChatAppEx", title: "设置"), .ignore)
        XCTAssertEqual(sensor.classifyWindowSurface(bundleIdentifier: "com.tencent.flue.WeChatAppEx", title: "微信登录"), .ignore)
        XCTAssertEqual(sensor.classifyWindowSurface(bundleIdentifier: "com.apple.Safari", title: "收藏"), .ignore)
        XCTAssertEqual(sensor.classifyWindowSurface(bundleIdentifier: "com.apple.Notes", title: "朋友圈"), .ignore)
    }

    // MARK: - 2. Moments Completeness, Fidelity, Scroll Dedup, Privacy & Guards

    func testMomentsHandlesPhotoGapsInlineTimeChromeCommentsAndTopEdgePosts() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureMomentsEnabled: true)

        // Realistic Moments layout:
        // - Top post starts at y=0.935 (above old 0.91 cutoff!)
        // - Photo gap (~0.22) between caption and location + inline time chrome ("2小时前 删除")
        // - Likes + comments BELOW timestamp must stay attached to Post 1, NEVER corrupting Post 2
        // - Post 2 is a short valid Chinese post ("新年快乐！") with English timestamp ("5 mins ago")
        let obs = [
            // Cover/pill noise above posts (should be ignored)
            item("3条新消息", x: 0.42, y: 0.945, w: 0.16, h: 0.02),
            // Post 1 starting near top edge
            item("林深", x: 0.14, y: 0.925, w: 0.08, h: 0.022),
            item("周末爬山看云海，顺便测试本地离线记录流程。", x: 0.14, y: 0.892, w: 0.68, h: 0.022),
            // Photo block occupies y ~ 0.66..0.87 (gap = 0.23 > 0.068!)
            item("杭州 · 龙井村", x: 0.14, y: 0.640, w: 0.18, h: 0.018),
            item("2小时前", x: 0.14, y: 0.610, w: 0.10, h: 0.018),
            item("删除", x: 0.26, y: 0.610, w: 0.06, h: 0.018),
            item("♡ 陈默, 周舟", x: 0.16, y: 0.578, w: 0.24, h: 0.018),
            item("陈默: 风景太震撼了！", x: 0.16, y: 0.548, w: 0.30, h: 0.018),
            item("林深 回复 陈默: 下次一起去", x: 0.16, y: 0.520, w: 0.34, h: 0.018),
            // Post 2 right below Post 1's comments box (gap ~0.045 < 0.068!)
            item("周舟", x: 0.14, y: 0.455, w: 0.08, h: 0.022),
            item("新年快乐！", x: 0.14, y: 0.422, w: 0.16, h: 0.022),
            item("5 mins ago", x: 0.14, y: 0.388, w: 0.14, h: 0.018),
        ]

        let result = try XCTUnwrap(sensor.buildMomentEvents(observations: obs, policy: policy))
        XCTAssertEqual(result.0, "朋友圈")
        XCTAssertEqual(result.1.count, 2, "Expected exactly 2 clean Moment posts without comment leakage or photo splits")

        let p1 = result.1[0]
        XCTAssertEqual(p1["kind"] as? String, "moment_post")
        XCTAssertEqual(p1["actor"] as? String, "林深")
        XCTAssertEqual((p1["content"] as? Event)?["text"] as? String, "周末爬山看云海，顺便测试本地离线记录流程。")
        let p1Ctx = try XCTUnwrap(p1["context"] as? Event)
        XCTAssertEqual(p1Ctx["time_hint"] as? String, "2小时前")
        XCTAssertEqual(p1Ctx["wechat_surface"] as? String, "moments")
        let p1Privacy = try XCTUnwrap(p1["privacy"] as? Event)
        XCTAssertEqual(p1Privacy["tier"] as? String, "local_only")
        XCTAssertEqual(p1Privacy["locked"] as? Bool, true)

        let p2 = result.1[1]
        XCTAssertEqual(p2["actor"] as? String, "周舟")
        XCTAssertEqual((p2["content"] as? Event)?["text"] as? String, "新年快乐！")
        let p2Ctx = try XCTUnwrap(p2["context"] as? Event)
        XCTAssertEqual(p2Ctx["time_hint"] as? String, "5 mins ago")
    }

    func testMomentsScrollDedupIgnoresCJKSpacingJitterAndTopClippedFragments() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureMomentsEnabled: true)

        let frame1 = [
            item("林深", x: 0.14, y: 0.80, w: 0.08),
            item("今天完成 AI 记忆系统第一阶段压测，端侧延迟稳定在 20ms。", x: 0.14, y: 0.76, w: 0.74),
            item("10分钟前", x: 0.14, y: 0.72, w: 0.12),
        ]
        let first = try XCTUnwrap(sensor.buildMomentEvents(observations: frame1, policy: policy))
        XCTAssertEqual(first.1.count, 1)

        // Frame 2: scrolled slightly upward, OCR omits CJK-ASCII spaces and time ticks to "11分钟前"
        let frame2 = [
            item("林深", x: 0.14, y: 0.88, w: 0.08),
            item("今天完成AI记忆系统第一阶段压测，端侧延迟稳定在20ms。", x: 0.14, y: 0.84, w: 0.74),
            item("11分钟前", x: 0.14, y: 0.80, w: 0.12),
        ]
        XCTAssertNil(sensor.buildMomentEvents(observations: frame2, policy: policy), "Spacing/time jitter must not duplicate Moment post")

        // Frame 3: author scrolled off top edge, leaving only clipped body + timestamp at top
        let frame3 = [
            item("今天完成 AI 记忆系统第一阶段压测，端侧延迟稳定在 20ms。", x: 0.14, y: 0.90, w: 0.74),
            item("12分钟前", x: 0.14, y: 0.86, w: 0.12),
        ]
        XCTAssertNil(sensor.buildMomentEvents(observations: frame3, policy: policy), "Top-clipped already-seen post must not re-emit")
    }

    func testMomentsRespectsDisabledSwitchPauseExclusionAndCoverOnlyGuard() {
        let (sensor, _, _) = makeSensor()
        let sample = [
            item("ExcludedAuthor", x: 0.14, y: 0.80, w: 0.18),
            item("这是一条应当被排除或关闭开关拦截的朋友圈动态。", x: 0.14, y: 0.76, w: 0.68),
            item("刚刚", x: 0.14, y: 0.72, w: 0.08),
        ]

        // Switch disabled
        var disabled = ChatAmbientPolicy(captureMomentsEnabled: false)
        XCTAssertNil(sensor.buildMomentEvents(observations: sample, policy: disabled))

        // Author excluded
        disabled.captureMomentsEnabled = true
        disabled.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: "ExcludedAuthor")]
        XCTAssertNil(sensor.buildMomentEvents(observations: sample, policy: disabled))

        // Cover-only / chrome-only frame must emit nothing
        let coverOnly = [
            item("朋友圈", x: 0.45, y: 0.96, w: 0.10),
            item("我的相册昵称", x: 0.66, y: 0.76, w: 0.18),
            item("轻触更换相册封面", x: 0.36, y: 0.82, w: 0.28),
            item("2条新消息", x: 0.42, y: 0.64, w: 0.16),
        ]
        XCTAssertNil(sensor.buildMomentEvents(observations: coverOnly, policy: ChatAmbientPolicy(captureMomentsEnabled: true)))

        // Paused sensor emits nothing
        let (pausedSensor, _, _) = makeSensor(paused: { true })
        let allowed = [
            item("林深", x: 0.14, y: 0.80, w: 0.08),
            item("暂停期间不得输出任何朋友圈动态事件。", x: 0.14, y: 0.76, w: 0.60),
            item("刚刚", x: 0.14, y: 0.72, w: 0.08),
        ]
        XCTAssertNil(pausedSensor.buildMomentEvents(observations: allowed, policy: ChatAmbientPolicy(captureMomentsEnabled: true)))
    }

    // MARK: - 3. Built-in Article Continuity, Fidelity, Overlap Dedup & Privacy

    func testArticleGenericWindowTitlePreservesArticleIdentityAcrossScrollsWithoutDuplication() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureArticlesEnabled: true, articlesDefaultShareable: false)

        // Scroll 1: top of article in a generic-title WeChatAppEx window ("微信")
        let scroll1 = [
            // Pinned browser tab title in y > 0.935
            item("端侧记忆系统架构演进指南", x: 0.18, y: 0.955, w: 0.40, h: 0.020),
            // Two-line large bold article title
            item("端侧记忆系统架构", x: 0.08, y: 0.865, w: 0.50, h: 0.038),
            item("演进指南", x: 0.08, y: 0.822, w: 0.26, h: 0.038),
            // Horizontally spaced meta row (gap > 0.09 between fragments!)
            item("原创", x: 0.08, y: 0.775, w: 0.06, h: 0.018),
            item("架构研究所", x: 0.18, y: 0.775, w: 0.14, h: 0.018),
            item("2026年12月31日 19:30", x: 0.45, y: 0.775, w: 0.24, h: 0.018),
            item("北京", x: 0.74, y: 0.775, w: 0.06, h: 0.018),
            // Paragraph 1 (wrapped across 2 Chinese lines -> should join without bogus mid-word space)
            item("在端侧构建个人记忆索引时，最关键的前提是保证", x: 0.08, y: 0.710, w: 0.82, h: 0.022),
            item("所有原始证据始终停留在用户本机磁盘内。", x: 0.08, y: 0.680, w: 0.76, h: 0.022),
            // Paragraph 2 (bottom-clipped at viewport bottom: only first line visible on Scroll 1)
            item("第二阶段需要把长文滚动切块与去重逻辑做成", x: 0.08, y: 0.610, w: 0.80, h: 0.022),
        ]

        let r1 = try XCTUnwrap(sensor.buildArticleEvents(observations: scroll1, windowTitle: "微信", policy: policy, window: 77))
        XCTAssertEqual(r1.1.count, 1)
        let ev1 = r1.1[0]
        let ctx1 = try XCTUnwrap(ev1["context"] as? Event)
        let artID1 = try XCTUnwrap(ctx1["article_id"] as? String)
        XCTAssertEqual(ctx1["article_title"] as? String, "端侧记忆系统架构演进指南")
        XCTAssertEqual(ctx1["account_name"] as? String, "架构研究所")
        XCTAssertEqual(ev1["actor"] as? String, "架构研究所")
        let text1 = try XCTUnwrap((ev1["content"] as? Event)?["text"] as? String)
        XCTAssertTrue(text1.contains("最关键的前提是保证所有原始证据始终停留在用户本机磁盘内。"), "Chinese wrapped lines should join cleanly: \(text1)")
        XCTAssertFalse(text1.contains("2026年12月31日"), "Metadata date line must not pollute article body")
        XCTAssertEqual((ev1["privacy"] as? Event)?["tier"] as? String, "local_only")
        XCTAssertEqual((ev1["privacy"] as? Event)?["locked"] as? Bool, true)

        // Scroll 2: title & meta scrolled off top; P2 is now complete (first line + newly revealed second line),
        // plus a short concluding paragraph P3 (11 chars < old 14-char cutoff!) and footer recommendations to strip.
        let scroll2 = [
            // Top-clipped tail of P1 (already captured -> must NOT duplicate!)
            item("所有原始证据始终停留在用户本机磁盘内。", x: 0.08, y: 0.895, w: 0.76, h: 0.022),
            // Complete P2 (line 1 already captured on Scroll 1; line 2 is newly revealed!)
            item("第二阶段需要把长文滚动切块与去重逻辑做成", x: 0.08, y: 0.825, w: 0.80, h: 0.022),
            item("幂等且可验证的纯内存流水线。", x: 0.08, y: 0.795, w: 0.56, h: 0.022),
            // Short concluding paragraph (11 chars)
            item("以上就是全部复盘结论。", x: 0.08, y: 0.725, w: 0.42, h: 0.022),
            // Footer chrome & unrelated recommendations (MUST NOT enter article body!)
            item("预览时标签不可点", x: 0.08, y: 0.640, w: 0.25, h: 0.018),
            item("阅读 1.2万", x: 0.08, y: 0.590, w: 0.16, h: 0.018),
            item("喜欢此内容的人还喜欢", x: 0.08, y: 0.520, w: 0.34, h: 0.020),
            item("毫不相干的推荐文章标题不应混入正文", x: 0.08, y: 0.470, w: 0.64, h: 0.022),
        ]

        let r2 = try XCTUnwrap(sensor.buildArticleEvents(observations: scroll2, windowTitle: "微信", policy: policy, window: 77))
        XCTAssertEqual(r2.1.count, 1)
        let ev2 = r2.1[0]
        let ctx2 = try XCTUnwrap(ev2["context"] as? Event)
        XCTAssertEqual(ctx2["article_id"] as? String, artID1, "Scrolling generic-title article must keep same article_id")
        XCTAssertEqual(ctx2["article_title"] as? String, "端侧记忆系统架构演进指南", "Scrolling must not turn body paragraph into fake title")
        let text2 = try XCTUnwrap((ev2["content"] as? Event)?["text"] as? String)
        XCTAssertFalse(text2.contains("所有原始证据"), "Already-seen P1 tail must not duplicate")
        XCTAssertFalse(text2.contains("第二阶段需要把长文滚动切块"), "Already-seen P2 prefix must not duplicate")
        XCTAssertTrue(text2.contains("幂等且可验证的纯内存流水线。"), "Newly revealed P2 tail must be captured")
        XCTAssertTrue(text2.contains("以上就是全部复盘结论。"), "Short newly revealed concluding paragraph must not be dropped")
        XCTAssertFalse(text2.contains("毫不相干的推荐文章"), "Footer recommendations must never contaminate article body")
    }

    func testArticleRespectsSwitchesOptInShareableAndRestrictiveOverrides() throws {
        let (sensor, _, _) = makeSensor()
        let obs = [
            item("公开技术专栏文章标题", x: 0.08, y: 0.86, w: 0.48, h: 0.032),
            item("原创 开源周刊 2026年12月31日", x: 0.08, y: 0.80, w: 0.48, h: 0.018),
            item("这是一段足够完整的公开技术文章正文内容，用于验证共享开关与隐私限制。", x: 0.08, y: 0.72, w: 0.82, h: 0.022),
        ]

        // 1. Disabled switch -> nil
        let disabled = ChatAmbientPolicy(captureArticlesEnabled: false, articlesDefaultShareable: true)
        XCTAssertNil(sensor.buildArticleEvents(observations: obs, windowTitle: "公开技术专栏文章标题", policy: disabled, window: 81))

        // 2. Explicit opt-in articlesDefaultShareable = true -> shareable
        var shareable = ChatAmbientPolicy(captureArticlesEnabled: true, articlesDefaultShareable: true)
        let evShareable = try XCTUnwrap(sensor.buildArticleEvents(observations: obs, windowTitle: "公开技术专栏文章标题", policy: shareable, window: 82)?.1.first)
        XCTAssertEqual((evShareable["privacy"] as? Event)?["tier"] as? String, "shareable")
        XCTAssertEqual((evShareable["privacy"] as? Event)?["locked"] as? Bool, false)

        // 3. Explicit restrictive sessionTiers narrows shareable back to local_only
        let (sensor2, _, _) = makeSensor()
        shareable.sessionTiers["开源周刊"] = "local_only"
        let evRestricted = try XCTUnwrap(sensor2.buildArticleEvents(observations: obs, windowTitle: "公开技术专栏文章标题", policy: shareable, window: 83)?.1.first)
        XCTAssertEqual((evRestricted["privacy"] as? Event)?["tier"] as? String, "local_only")
        XCTAssertEqual((evRestricted["privacy"] as? Event)?["locked"] as? Bool, true)

        // 4. Excluded account -> nil
        let (sensor3, _, _) = makeSensor()
        var excluded = ChatAmbientPolicy(captureArticlesEnabled: true)
        excluded.ambientExcludeTitles = [ChatAmbientPolicy.canonicalSessionKey(for: "开源周刊")]
        XCTAssertNil(sensor3.buildArticleEvents(observations: obs, windowTitle: "公开技术专栏文章标题", policy: excluded, window: 84))
    }

    // MARK: - 4. Favorites Completeness (Standalone + Main-Window Tab), Dedup & Cross-Surface Guards

    func testStandaloneFavoritesListSplitsCardsStripsSidebarAndDeduplicatesOnScroll() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureFavoritesEnabled: true)

        // Standalone Favorites window with left category sidebar + 2 right-pane favorite cards
        let sidebar = [
            item("全部收藏", x: 0.04, y: 0.86, w: 0.14),
            item("最近使用", x: 0.04, y: 0.80, w: 0.14),
            item("笔记", x: 0.04, y: 0.74, w: 0.10),
            item("图片与视频", x: 0.04, y: 0.68, w: 0.16),
            item("文件", x: 0.04, y: 0.62, w: 0.10),
            item("链接", x: 0.04, y: 0.56, w: 0.10),
            item("聊天记录", x: 0.04, y: 0.50, w: 0.14),
        ]
        let card1 = [
            item("端侧连接器发布清单与签名核验步骤", x: 0.30, y: 0.82, w: 0.55),
            item("来自 工程笔记 2026/12/28", x: 0.30, y: 0.78, w: 0.32),
        ]
        let card2 = [
            item("季度架构复盘备忘.pdf 2.4 MB", x: 0.30, y: 0.66, w: 0.44),
            item("来自 林深 昨天", x: 0.30, y: 0.62, w: 0.24),
        ]
        let card3 = [
            item("https://example.invalid/spec/memory-v2 本地协议文档", x: 0.30, y: 0.50, w: 0.60),
            item("来自 周舟 2026/12/30", x: 0.30, y: 0.46, w: 0.28),
        ]

        // Frame 1: cards 1 & 2 visible
        let r1 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: sidebar + card1 + card2,
            surface: .favorites,
            windowTitle: "收藏",
            paneLeft: 0.02,
            policy: policy,
            window: 91
        ))
        XCTAssertEqual(r1.1.count, 2, "Favorites list must emit one event per visible card instead of monolithic blob")
        let texts1 = r1.1.compactMap { ($0["content"] as? Event)?["text"] as? String }
        XCTAssertTrue(texts1.allSatisfy { !$0.contains("图片与视频") && !$0.contains("全部收藏") }, "Favorites sidebar chrome must never leak into captured items")
        if texts1.count >= 2 {
            XCTAssertTrue(texts1[0].contains("端侧连接器发布清单"))
            XCTAssertTrue(texts1[1].contains("季度架构复盘备忘.pdf"))
        }
        XCTAssertTrue(r1.1.allSatisfy { ($0["privacy"] as? Event)?["tier"] as? String == "local_only" })

        // Frame 2: scrolled down by 1 card -> card2 + card3 visible; ONLY card3 should be emitted!
        let card2Shifted = [
            item("季度架构复盘备忘.pdf 2.4 MB", x: 0.30, y: 0.82, w: 0.44),
            item("来自 林深 昨天", x: 0.30, y: 0.78, w: 0.24),
        ]
        let r2 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: sidebar + card2Shifted + card3,
            surface: .favorites,
            windowTitle: "收藏",
            paneLeft: 0.02,
            policy: policy,
            window: 91
        ))
        XCTAssertEqual(r2.1.count, 1, "Scrolling Favorites list by one item must emit only the newly revealed card")
        let text2 = try XCTUnwrap((r2.1[0]["content"] as? Event)?["text"] as? String)
        XCTAssertTrue(text2.contains("本地协议文档"))
        XCTAssertEqual((r2.1[0]["content"] as? Event)?["url"] as? String, "https://example.invalid/spec/memory-v2")
    }

    func testStandaloneFavoriteDetailWindowAndMainWindowFavoritesTabViaSyntheticCGImage() throws {
        let (sensor, _, _) = makeSensor()

        // 1. Standalone "收藏详情" window (single short note, no sidebar) — previously misclassified as .chat and dropped!
        let detailImage = renderCanvas(width: 1100, height: 800, bgGray: 0.99) { _, _, h in
            drawText("端侧验收检查表", x: 70, y: CGFloat(h - 140), size: 34, weight: .semibold)
            drawText("第一项：确认所有非聊天表面严格遵循开关与本地私密边界。", x: 70, y: CGFloat(h - 230), size: 24)
            drawText("第二项：核对滚动拼合无重复且无尾部丢失。", x: 70, y: CGFloat(h - 290), size: 24)
        }
        let favOnlyPolicy = ChatAmbientPolicy(
            ambientOcrEnabled: false,
            captureMomentsEnabled: false,
            captureArticlesEnabled: false,
            captureFavoritesEnabled: true
        )
        let detailOutcome = try sensor.processCapturedImage(
            detailImage,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "收藏详情",
            windowWidth: 550,
            window: 101,
            policy: favOnlyPolicy
        )
        guard case .produced(_, let detailEvents, _) = detailOutcome else {
            return XCTFail("Standalone 收藏详情 window must produce a favorite_item event")
        }
        XCTAssertEqual(detailEvents.count, 1)
        XCTAssertEqual(detailEvents[0]["kind"] as? String, "favorite_item")
        XCTAssertEqual((detailEvents[0]["privacy"] as? Event)?["tier"] as? String, "local_only")
        let detailText = try XCTUnwrap((detailEvents[0]["content"] as? Event)?["text"] as? String)
        XCTAssertTrue(detailText.contains("确认所有非聊天表面"), "Expected note body in detailText: \(detailText)")

        // 2. Main WeChat window ("微信") opened on the Favorites tab ("全部收藏" + search box on top row + Favorites sidebar)!
        let mainFavImage = renderCanvas(width: 1600, height: 1000, bgGray: 0.98, sidebarWidth: 460, sidebarGray: 0.93) { ctx, w, h in
            ctx.setFillColor(gray: 0.80, alpha: 1)
            ctx.fill(CGRect(x: 460, y: h - 114, width: w - 460, height: 2))
            // Left Favorites category sidebar
            drawText("全部收藏", x: 70, y: CGFloat(h - 160), size: 26, weight: .medium)
            drawText("最近使用", x: 70, y: CGFloat(h - 230), size: 24)
            drawText("笔记", x: 70, y: CGFloat(h - 300), size: 24)
            drawText("图片与视频", x: 70, y: CGFloat(h - 370), size: 24)
            drawText("文件", x: 70, y: CGFloat(h - 440), size: 24)
            drawText("链接", x: 70, y: CGFloat(h - 510), size: 24)
            drawText("聊天记录", x: 70, y: CGFloat(h - 580), size: 24)
            // Right pane top header row with "全部收藏" AND "搜索" (previously caused leftHeaderGroup to return nil!)
            drawText("全部收藏", x: 520, y: CGFloat(h - 76), size: 30, weight: .medium)
            drawText("搜索", x: 960, y: CGFloat(h - 76), size: 24, color: .darkGray)
            // Right pane favorite items
            drawText("周度研发复盘模板与本地存储原则", x: 520, y: CGFloat(h - 220), size: 26)
            drawText("来自 工程归档 2026/12/29", x: 520, y: CGFloat(h - 270), size: 20, color: .darkGray)
            drawText("本地评测脚本使用说明与边界约束", x: 520, y: CGFloat(h - 430), size: 26)
            drawText("来自 质量小组 昨天", x: 520, y: CGFloat(h - 480), size: 20, color: .darkGray)
        }
        let mainOutcome = try sensor.processCapturedImage(
            mainFavImage,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 800,
            window: 102,
            policy: favOnlyPolicy
        )
        guard case .produced(_, let mainFavEvents, _) = mainOutcome else {
            return XCTFail("Main-window Favorites tab (全部收藏 + 搜索) must produce favorite_item events")
        }
        XCTAssertEqual(mainFavEvents.count, 2, "Expected 2 distinct favorite cards from main-window Favorites tab")
        XCTAssertTrue(mainFavEvents.allSatisfy { ($0["kind"] as? String) == "favorite_item" })
        XCTAssertTrue(mainFavEvents.allSatisfy { ($0["privacy"] as? Event)?["tier"] as? String == "local_only" })

        // 3. Cross-surface guard: when captureFavoritesEnabled = false and ambientOcrEnabled + ocrCaptureAllLocalOnly = true,
        // the EXACT same main-window Favorites tab MUST produce NO events (never leaking into Chat!).
        let chatOnlyAllPolicy = ChatAmbientPolicy(
            ambientOcrEnabled: true,
            ocrCaptureAllLocalOnly: true,
            captureMomentsEnabled: false,
            captureArticlesEnabled: false,
            captureFavoritesEnabled: false
        )
        let (sensorGuard, _, _) = makeSensor()
        let blockedOutcome = try sensorGuard.processCapturedImage(
            mainFavImage,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 800,
            window: 103,
            policy: chatOnlyAllPolicy
        )
        if case .produced(_, let leaked, _) = blockedOutcome {
            XCTFail("Favorites tab leaked \(leaked.count) event(s) when captureFavoritesEnabled=false")
        }
    }

    func testLegitimateChatNamedNotesIsNotStolenAsFavorites() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(
            ambientOcrEnabled: true,
            ocrCaptureAllLocalOnly: true,
            captureFavoritesEnabled: true
        )
        // Main window where left sidebar shows normal chats (NOT Favorites categories) and active chat is named "笔记"
        let chatNamedNotes = renderCanvas(width: 1600, height: 1000, bgGray: 0.98, sidebarWidth: 460, sidebarGray: 0.93) { ctx, w, h in
            ctx.setFillColor(gray: 0.78, alpha: 1)
            ctx.fill(CGRect(x: 460, y: h - 114, width: w - 460, height: 2))
            ctx.fill(CGRect(x: 460, y: 180, width: w - 460, height: 3))
            // Normal chat list in sidebar
            drawText("ORCHARD ROOM", x: 50, y: CGFloat(h - 180), size: 24)
            drawText("14:20 收到", x: 50, y: CGFloat(h - 220), size: 18, color: .darkGray)
            drawText("笔记", x: 50, y: CGFloat(h - 320), size: 24)
            drawText("昨天 好的", x: 50, y: CGFloat(h - 360), size: 18, color: .darkGray)
            // Right pane chat header & green bubble
            drawText("笔记", x: 520, y: CGFloat(h - 76), size: 32, weight: .medium)
            ctx.setFillColor(red: 0.55, green: 0.93, blue: 0.50, alpha: 1)
            ctx.fill(CGRect(x: 1060, y: 540, width: 420, height: 76))
            drawText("ALPHA CHAT REPLY", x: 1090, y: 562, size: 26)
        }
        let outcome = try sensor.processCapturedImage(
            chatNamedNotes,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 800,
            window: 104,
            policy: policy
        )
        guard case .produced(_, let events, _) = outcome else {
            return XCTFail("Chat with contact named 笔记 must still be captured as visible_message")
        }
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0]["kind"] as? String, "visible_message", "Legitimate chat named 笔记 must never be stolen as favorite_item")
    }

    // MARK: - 5. Loopback Delivery Confirmation & Non-Poisoning Scroll Lifecycle

    func testFailedDeliveryDoesNotPoisonSurfaceDedupAndDuplicateScrollDoesNotWipeDedupState() async throws {
        // Response 1: HTTP 503 (delivery fails -> dedup MUST NOT commit!)
        // Response 2: HTTP 200 (retry succeeds -> delivers all events and commits!)
        // Response 3: HTTP 200 (subsequent new scroll frame delivers ONLY new content!)
        let hub = try EphemeralLoopbackHub(responses: [
            .init(status: 503, body: #"{"ok":false,"error":"temporary"}"#),
        ])
        defer { hub.stop() }

        let (sensor, _, _) = makeSensor(baseURL: hub.url)
        let policy = ChatAmbientPolicy(captureArticlesEnabled: true, articlesDefaultShareable: false)

        let articlePage1 = renderCanvas(width: 1200, height: 900, bgGray: 0.99) { _, _, h in
            drawText("本地记忆管道容错设计", x: 90, y: CGFloat(h - 140), size: 34, weight: .semibold)
            drawText("原创 系统小组 2026年12月31日", x: 90, y: CGFloat(h - 205), size: 20, color: .darkGray)
            drawText("第一段：只有在本地总线返回完整确认回执之后，才允许提交已读去重状态。", x: 90, y: CGFloat(h - 310), size: 24)
        }
        // Page 1 slightly repainted (e.g. hover indicator dot at corner -> different pixel hash, SAME paragraphs!)
        let articlePage1Hovered = renderCanvas(width: 1200, height: 900, bgGray: 0.99) { ctx, w, h in
            ctx.setFillColor(gray: 0.5, alpha: 1)
            ctx.fill(CGRect(x: w - 40, y: 120, width: 12, height: 12))
            drawText("本地记忆管道容错设计", x: 90, y: CGFloat(h - 140), size: 34, weight: .semibold)
            drawText("原创 系统小组 2026年12月31日", x: 90, y: CGFloat(h - 205), size: 20, color: .darkGray)
            drawText("第一段：只有在本地总线返回完整确认回执之后，才允许提交已读去重状态。", x: 90, y: CGFloat(h - 310), size: 24)
        }
        // Page 2 scrolled down: Page 1 paragraph + brand new Page 2 paragraph
        let articlePage2 = renderCanvas(width: 1200, height: 900, bgGray: 0.99) { _, _, h in
            drawText("第一段：只有在本地总线返回完整确认回执之后，才允许提交已读去重状态。", x: 90, y: CGFloat(h - 200), size: 24)
            drawText("第二段：当滚动停留在已读段落时，不能触发中断清空已读去重缓存。", x: 90, y: CGFloat(h - 340), size: 24)
        }

        // Pass 1: HTTP 503 -> returns nil, must NOT poison dedup!
        let r1 = try await sensor.runSyntheticCapturePass(
            image: articlePage1,
            bundleIdentifier: "com.tencent.flue.WeChatAppEx",
            windowTitle: "本地记忆管道容错设计",
            windowWidth: 600,
            window: 201,
            policy: policy
        )
        XCTAssertNil(r1, "HTTP 503 must return nil")

        // Pass 2: retry same image -> HTTP 200 -> MUST still deliver Page 1!
        let r2 = try await sensor.runSyntheticCapturePass(
            image: articlePage1,
            bundleIdentifier: "com.tencent.flue.WeChatAppEx",
            windowTitle: "本地记忆管道容错设计",
            windowWidth: 600,
            window: 201,
            policy: policy
        )
        XCTAssertEqual(r2, 1, "Retry after 503 must deliver Page 1 without being poisoned by earlier failed attempt")

        // Pass 3: hovered frame (different pixel hash, zero new paragraphs) -> returns 0, MUST NOT wipe dedup cache!
        let r3 = try await sensor.runSyntheticCapturePass(
            image: articlePage1Hovered,
            bundleIdentifier: "com.tencent.flue.WeChatAppEx",
            windowTitle: "本地记忆管道容错设计",
            windowWidth: 600,
            window: 201,
            policy: policy
        )
        XCTAssertEqual(r3, 0, "Already-captured hovered frame must return 0 without triggering interrupt wipe")

        // Pass 4: scrolled to Page 2 -> MUST deliver ONLY Paragraph 2 (NOT re-emitting Paragraph 1!)
        let r4 = try await sensor.runSyntheticCapturePass(
            image: articlePage2,
            bundleIdentifier: "com.tencent.flue.WeChatAppEx",
            windowTitle: "本地记忆管道容错设计",
            windowWidth: 600,
            window: 201,
            policy: policy
        )
        XCTAssertEqual(r4, 1)

        let batches = hub.snapshotBatches()
        XCTAssertEqual(batches.count, 3, "Expected 503 attempt + Page 1 retry + Page 2 delta (no batch sent on hovered frame)")
        let page2Text = try XCTUnwrap((batches.last?.first?["content"] as? Event)?["text"] as? String)
        XCTAssertTrue(page2Text.contains("第二段"))
        XCTAssertFalse(page2Text.contains("第一段"), "Dedup cache must have survived hovered frame so Paragraph 1 is not duplicated")
    }

    func testGenericTitleArticleSwitchesCleanlyToSecondArticleAndRejectsLoadingPlaceholder() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureArticlesEnabled: true)

        // Loading placeholder only -> nil
        let loading = [
            item("返回", x: 0.04, y: 0.95, w: 0.08),
            item("正在加载...", x: 0.42, y: 0.50, w: 0.16),
        ]
        XCTAssertNil(sensor.buildArticleEvents(observations: loading, windowTitle: "微信", policy: policy, window: 210))

        // Article 1
        let art1 = [
            item("第一篇端侧架构笔记", x: 0.08, y: 0.86, w: 0.48, h: 0.036),
            item("原创 系统观察 2026年12月30日", x: 0.08, y: 0.80, w: 0.48, h: 0.018),
            item("第一篇文章专注于纯内存光学识别管线的边界设计与性能控制。", x: 0.08, y: 0.72, w: 0.82, h: 0.022),
        ]
        let r1 = try XCTUnwrap(sensor.buildArticleEvents(observations: art1, windowTitle: "微信", policy: policy, window: 210))
        let id1 = try XCTUnwrap((r1.1[0]["context"] as? Event)?["article_id"] as? String)

        // Article 2 opened in the SAME generic-title window (new header + new metadata, zero overlap)
        let art2 = [
            item("第二篇隐私权限治理复盘", x: 0.08, y: 0.86, w: 0.52, h: 0.036),
            item("原创 安全实验室 2026年12月31日", x: 0.08, y: 0.80, w: 0.50, h: 0.018),
            item("第二篇文章讨论严格本地私密策略以及显式授权机制如何避免跨面泄漏。", x: 0.08, y: 0.72, w: 0.84, h: 0.022),
        ]
        let r2 = try XCTUnwrap(sensor.buildArticleEvents(observations: art2, windowTitle: "微信", policy: policy, window: 210))
        let ctx2 = try XCTUnwrap(r2.1[0]["context"] as? Event)
        XCTAssertNotEqual(ctx2["article_id"] as? String, id1, "Opening a new article in the same generic window must start a new article_id")
        XCTAssertEqual(ctx2["article_title"] as? String, "第二篇隐私权限治理复盘")
        XCTAssertEqual(ctx2["account_name"] as? String, "安全实验室")
    }

    func testAChatNamedAfterASurfaceDoesNotTurnMessagesOrDraftsIntoReadingActivity() throws {
        let (sensor, _, _) = makeSensor()
        var policy = ChatAmbientPolicy(ambientOcrEnabled: false, captureArticlesEnabled: true,
                                       captureFavoritesEnabled: true)
        policy.articlesDefaultShareable = true
        for label in ["文章", "收藏"] {
            let image = renderCanvas(width: 1600, height: 1000, bgGray: 0.98, sidebarWidth: 460, sidebarGray: 0.93) { ctx, w, h in
                ctx.setFillColor(gray: 0.78, alpha: 1)
                ctx.fill(CGRect(x: 460, y: h - 114, width: w - 460, height: 2))
                ctx.fill(CGRect(x: 460, y: 180, width: w - 460, height: 3))
                drawText(label, x: 520, y: CGFloat(h - 76), size: 32, weight: .medium)
                drawText("今天的项目讨论里有值得记录的部分", x: 540, y: 790, size: 30)
                drawText("需要稍后在本地确认要不要整理这些材料。", x: 540, y: 575, size: 26)
                drawText("来自 讨论组 2026/12/29", x: 540, y: 510, size: 22)
                drawText("这是一条未发送的输入框内容。", x: 540, y: 70, size: 26)
            }
            let outcome = try sensor.processCapturedImage(image, bundleIdentifier: "com.tencent.xinWeChat",
                                                         windowTitle: "微信 (10)", windowWidth: 800,
                                                         window: 343, policy: policy, force: true)
            if case .produced = outcome { XCTFail("Header alone must not activate \(label)") }
        }
    }

    func testSameWindowUnrelatedArticleWithoutMetadataDoesNotInheritPriorAuthor() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureArticlesEnabled: true)
        let first = [
            item("合成实验第一期文章", x: 0.1, y: 0.87, h: 0.045),
            item("通讯团队", x: 0.1, y: 0.78, w: 0.10),
            item("2026年12月30日", x: 0.31, y: 0.78, w: 0.16),
            item("本期主要探讨室内观测和记录仪器的选择方法。", x: 0.1, y: 0.6)
        ]
        let next = [
            item("合成实验第二期关于陶瓷的文章", x: 0.1, y: 0.86, h: 0.045),
            item("釉面在不同烧制温度下会产生难以预料的色彩。", x: 0.1, y: 0.55)
        ]
        let a = try XCTUnwrap(sensor.buildArticleEvents(observations: first, windowTitle: "微信", policy: policy, window: 474))
        let b = try XCTUnwrap(sensor.buildArticleEvents(observations: next, windowTitle: "微信", policy: policy, window: 474))
        let left = try XCTUnwrap(a.1.first?["context"] as? Event)
        let right = try XCTUnwrap(b.1.first?["context"] as? Event)
        XCTAssertNotEqual(left["article_id"] as? String, right["article_id"] as? String)
        XCTAssertNotEqual(right["account_name"] as? String, "通讯团队")
    }

    func testUnapprovedChatAndDisabledSwitchesNeverCrossSurfaceLeakViaSyntheticCGImage() throws {
        let (sensor, _, _) = makeSensor()

        // Unapproved chat whose messages mention Favorites & Article keywords
        let unapprovedChat = renderCanvas(width: 1600, height: 1000, bgGray: 0.98, sidebarWidth: 460, sidebarGray: 0.93) { ctx, w, h in
            ctx.setFillColor(gray: 0.78, alpha: 1)
            ctx.fill(CGRect(x: 460, y: h - 114, width: w - 460, height: 2))
            ctx.fill(CGRect(x: 460, y: 180, width: w - 460, height: 3))
            drawText("PRIVATE ROOM", x: 50, y: CGFloat(h - 180), size: 24)
            drawText("15:10 刚刚", x: 50, y: CGFloat(h - 220), size: 18, color: .darkGray)
            drawText("PRIVATE ROOM", x: 520, y: CGFloat(h - 76), size: 32, weight: .medium)
            drawText("请帮忙阅读原文并点在看，然后加入全部收藏。", x: 540, y: 620, size: 24)
        }
        let selectivePolicy = ChatAmbientPolicy(
            ambientOcrEnabled: true,
            ocrCaptureAllLocalOnly: false,
            captureMomentsEnabled: true,
            captureArticlesEnabled: true,
            captureFavoritesEnabled: true,
            ambientWatchTitles: ["orchardroom"]
        )
        let chatOutcome = try sensor.processCapturedImage(
            unapprovedChat,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowWidth: 800,
            window: 220,
            policy: selectivePolicy
        )
        if case .produced(_, let events, _) = chatOutcome {
            XCTFail("Unapproved chat must never leak to any surface, emitted \(events.count)")
        }

        // Standalone Moments CGImage with Moments enabled vs disabled
        let momentsImg = renderCanvas(width: 1100, height: 900, bgGray: 0.99) { _, _, h in
            drawText("林深", x: 160, y: CGFloat(h - 90), size: 26, weight: .semibold)
            drawText("端侧朋友圈独立窗口视觉识别验证通过。", x: 160, y: CGFloat(h - 150), size: 24)
            drawText("15分钟前 删除", x: 160, y: CGFloat(h - 390), size: 20, color: .darkGray)
        }
        let momentsDisabled = ChatAmbientPolicy(ambientOcrEnabled: true, ocrCaptureAllLocalOnly: true, captureMomentsEnabled: false)
        let mBlocked = try sensor.processCapturedImage(
            momentsImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "朋友圈",
            windowWidth: 550,
            window: 221,
            policy: momentsDisabled
        )
        if case .produced = mBlocked {
            XCTFail("Disabled captureMomentsEnabled must produce no events")
        }

        let mAllowed = try sensor.processCapturedImage(
            momentsImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "朋友圈",
            windowWidth: 550,
            window: 221,
            policy: ChatAmbientPolicy(captureMomentsEnabled: true)
        )
        guard case .produced(_, let mEvents, _) = mAllowed else {
            return XCTFail("Visibly opened Moments window must produce moment_post")
        }
        XCTAssertEqual(mEvents.count, 1)
        XCTAssertEqual(mEvents[0]["kind"] as? String, "moment_post")
        XCTAssertEqual((mEvents[0]["privacy"] as? Event)?["tier"] as? String, "local_only")

        // Standalone Favorite Note ("笔记" without matching chat header) + Subscriptions ("订阅号消息")
        let noteImg = renderCanvas(width: 1000, height: 760, bgGray: 0.99) { _, _, h in
            drawText("年度阅读书单摘录", x: 70, y: CGFloat(h - 120), size: 32, weight: .semibold)
            drawText("保留离线原始证据，避免静默丢弃短收藏条目。", x: 70, y: CGFloat(h - 210), size: 24)
        }
        let noteDisabled = ChatAmbientPolicy(ambientOcrEnabled: true, ocrCaptureAllLocalOnly: true, captureFavoritesEnabled: false)
        let noteBlocked = try sensor.processCapturedImage(
            noteImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "笔记",
            windowWidth: 500,
            window: 222,
            policy: noteDisabled
        )
        if case .produced = noteBlocked {
            XCTFail("Standalone Favorite Note must not leak to chat when captureFavoritesEnabled=false")
        }
        let noteAllowed = try sensor.processCapturedImage(
            noteImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "笔记",
            windowWidth: 500,
            window: 222,
            policy: ChatAmbientPolicy(ambientOcrEnabled: false, captureFavoritesEnabled: true)
        )
        guard case .produced(_, let noteEvents, _) = noteAllowed else {
            return XCTFail("Standalone Favorite Note (笔记) must produce favorite_item when captureFavoritesEnabled=true")
        }
        XCTAssertEqual(noteEvents.count, 1)
        XCTAssertEqual(noteEvents[0]["kind"] as? String, "favorite_item")
        XCTAssertEqual((noteEvents[0]["privacy"] as? Event)?["tier"] as? String, "local_only")

        // Main-bundle built-in article window ("端侧架构解析 - 微信")
        let mainArticleImg = renderCanvas(width: 1100, height: 860, bgGray: 0.99) { _, _, h in
            drawText("端侧架构解析", x: 80, y: CGFloat(h - 120), size: 34, weight: .semibold)
            drawText("原创 架构实验室 2026年12月31日", x: 80, y: CGFloat(h - 180), size: 20, color: .darkGray)
            drawText("主进程打开的内置文章窗口同样应当按文章面路由并保留本地私密。", x: 80, y: CGFloat(h - 270), size: 24)
        }
        let artOutcome = try sensor.processCapturedImage(
            mainArticleImg,
            bundleIdentifier: "com.tencent.xinWeChat",
            windowTitle: "端侧架构解析 - 微信",
            windowWidth: 550,
            window: 223,
            policy: ChatAmbientPolicy(ambientOcrEnabled: false, captureArticlesEnabled: true, articlesDefaultShareable: false)
        )
        guard case .produced(_, let artEvents, _) = artOutcome else {
            return XCTFail("Main-bundle built-in article window must produce article_read")
        }
        XCTAssertEqual(artEvents.count, 1)
        XCTAssertEqual(artEvents[0]["kind"] as? String, "article_read")
        XCTAssertEqual((artEvents[0]["privacy"] as? Event)?["tier"] as? String, "local_only")
    }

    func testStandaloneFavoriteNoteScrollAndSubscriptionsFeedDeduplicateCleanly() throws {
        let (sensor, _, _) = makeSensor()
        let policy = ChatAmbientPolicy(captureFavoritesEnabled: true)

        // 1. Standalone Favorite Note scrolling (Frame 1: P1 + P2; Frame 2: P2 + P3 -> only P3 emitted)
        let notePage1 = [
            item("第一段：端侧收藏笔记在滚动时需要按段落去重。", x: 0.06, y: 0.84, w: 0.72),
            item("第二段：不能因为窗口滚动而把已读段落再次重复写入。", x: 0.06, y: 0.74, w: 0.76),
        ]
        let notePage2 = [
            item("第二段：不能因为窗口滚动而把已读段落再次重复写入。", x: 0.06, y: 0.84, w: 0.76),
            item("第三段：新增滚动出来的尾部段落应当完整保留。", x: 0.06, y: 0.74, w: 0.70),
        ]
        let nr1 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: notePage1, surface: .favorites, windowTitle: "收藏详情", paneLeft: 0.02, policy: policy, window: 301
        ))
        XCTAssertEqual(nr1.1.count, 1)
        let nr2 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: notePage2, surface: .favorites, windowTitle: "收藏详情", paneLeft: 0.02, policy: policy, window: 301
        ))
        XCTAssertEqual(nr2.1.count, 1)
        let noteText2 = try XCTUnwrap((nr2.1[0]["content"] as? Event)?["text"] as? String)
        XCTAssertTrue(noteText2.contains("第三段"))
        XCTAssertFalse(noteText2.contains("第二段"), "Scrolled Favorite Note must not duplicate already-captured paragraph")

        // 2. Subscriptions ("订阅号消息") splits pushed account cards and deduplicates on scroll
        let subFrame1 = [
            item("架构周刊 2小时前", x: 0.08, y: 0.86, w: 0.28),
            item("端侧记忆系统的增量同步与隐私分层实践", x: 0.08, y: 0.82, w: 0.68),
            item("工程观察 昨天 18:30", x: 0.08, y: 0.68, w: 0.30),
            item("本地视觉识别如何避免跨窗口误收与重复归档", x: 0.08, y: 0.64, w: 0.70),
        ]
        let sr1 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: subFrame1, surface: .favorites, windowTitle: "订阅号消息", paneLeft: 0.02, policy: policy, window: 302
        ))
        XCTAssertEqual(sr1.1.count, 2, "Subscriptions feed must emit one favorite_item per pushed card")
        XCTAssertEqual(sr1.1[0]["actor"] as? String, "架构周刊")
        XCTAssertEqual(sr1.1[1]["actor"] as? String, "工程观察")

        let subFrame2 = [
            item("工程观察 昨天 18:30", x: 0.08, y: 0.86, w: 0.30),
            item("本地视觉识别如何避免跨窗口误收与重复归档", x: 0.08, y: 0.82, w: 0.70),
            item("系统实验室 3天前", x: 0.08, y: 0.68, w: 0.28),
            item("离线合成基准测试集构建方法", x: 0.08, y: 0.64, w: 0.54),
        ]
        let sr2 = try XCTUnwrap(sensor.buildSurfaceSnapshotEvents(
            observations: subFrame2, surface: .favorites, windowTitle: "订阅号消息", paneLeft: 0.02, policy: policy, window: 302
        ))
        XCTAssertEqual(sr2.1.count, 1, "Scrolling Subscriptions feed must emit only the newly revealed card")
        XCTAssertEqual(sr2.1[0]["actor"] as? String, "系统实验室")
    }
}
