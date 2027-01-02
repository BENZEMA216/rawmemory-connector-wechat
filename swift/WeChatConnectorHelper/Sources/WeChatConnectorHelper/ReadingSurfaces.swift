import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    static let ignoredUtilityExact: Set<String> = [
        "图片查看", "图片与视频", "文件预览", "设置", "偏好设置", "微信设置", "通讯录",
        "登录", "微信登录", "语音通话", "视频通话",
        "settings", "preferences", "image viewer", "file preview", "contacts", "login",
        "wechat login", "voice call", "video call",
    ]
    static let ignoredUtilityPrefixes: [String] = [
        "图片查看", "图片与视频", "文件预览", "微信登录", "语音通话", "视频通话",
        "设置 -", "偏好设置 -", "settings -", "preferences -",
    ]
    static let momentsExactTitles: Set<String> = [
        "朋友圈", "朋友圈详情", "微信朋友圈", "朋友圈 - 微信", "微信 - 朋友圈",
        "moments", "moments details", "moment details", "wechat moments",
        "moments - wechat", "wechat - moments",
    ]
    static let favoritesExactTitles: Set<String> = [
        "收藏", "全部收藏", "微信收藏", "我的收藏", "收藏夹", "收藏详情", "收藏笔记", "笔记详情",
        "收藏 - 微信", "微信 - 收藏", "订阅号消息", "订阅号", "服务号",
        "favorites", "all favorites", "wechat favorites", "my favorites",
        "favorite details", "favorites details", "favorite detail", "favorite note",
        "favorites - wechat", "wechat - favorites",
        "subscriptions", "subscription accounts", "official account messages",
    ]
    static let favoritesTitlePrefixes: [String] = [
        "收藏 - ", "收藏详情 - ", "收藏笔记 - ", "微信收藏 - ", "订阅号消息 - ",
        "favorites - ", "favorite - ", "favorite details - ", "favorite note - ",
    ]
    static let articleExactTitles: Set<String> = [
        "看一看", "搜一搜", "公众号", "网页", "微信浏览器", "文章",
        "top stories", "official accounts", "web page", "wechat browser",
    ]
    static let articleTitlePrefixes: [String] = [
        "公众号 - ", "看一看 - ", "搜一搜 - ", "网页 - ", "微信浏览器 - ",
        "official accounts - ", "top stories - ",
    ]
    static let favoritesSidebarLabels: Set<String> = [
        "全部收藏", "最近使用", "笔记", "图片与视频", "文件", "链接", "聊天记录", "语音",
        "音乐与音频", "音乐", "标签", "新建笔记", "位置", "搜索收藏",
        "all favorites", "recent", "notes", "photos & videos", "files", "links",
        "chat history", "voice", "music & audio", "music", "tags", "new note", "location",
    ]
    static let ambiguousFavoritesHeaders: Set<String> = [
        "最近使用", "笔记", "链接", "文件", "图片与视频", "语音", "聊天记录", "标签", "新建笔记", "搜索",
        "recent", "notes", "links", "files", "photos & videos", "voice", "chat history", "tags", "new note", "search",
    ]
    static let favoritesChromeExact: Set<String> = [
        "全部收藏", "最近使用", "新建笔记", "搜索收藏", "搜索订阅号", "管理标签", "按时间排序",
        "无更多收藏", "暂无收藏", "添加标签", "在聊天中置顶", "导出为图片", "转存", "收藏详情",
        "收藏笔记", "微信收藏", "订阅号消息", "订阅号", "服务号", "我的收藏", "收藏夹",
        "all favorites", "favorites", "favorite details", "favorite note", "new note",
        "no more favorites", "add tag", "delete", "more", "share", "forward",
    ]
    static let momentsExtraChromeExact: Set<String> = [
        "消息列表", "发表文字", "发消息", "取消赞", "回复", "查看全文", "收起全文",
        "更换相册封面", "拍一张", "从相册选择", "关闭", "返回", "置顶", "投诉", "举报",
        "仅自己可见", "部分可见", "like", "comment", "delete", "full text", "collapse",
        "refresh", "more", "cancel", "moments", "••", "..",
    ]
    static let articleExtraChromeExact: Set<String> = [
        "划线", "听全文", "预览时标签不可点", "留言", "点赞", "转发给朋友", "分享到朋友圈",
        "在浏览器打开", "关闭观看更多", "退出全屏", "切换到竖屏全屏", "轻触查看原文",
        "微信扫一扫关注该公众号", "复制文章链接", "投诉此文章", "字号", "深色模式",
        "正在加载", "加载中", "正在加载...", "加载中...",
        "请在微信客户端打开链接", "该内容已被发布者删除", "此内容因违规无法查看",
    ]
    static let articleRecommendationCutoffs: [String] = [
        "喜欢此内容的人还喜欢", "推荐阅读", "往期推荐", "精选留言",
        "以下留言由公众号筛选后显示", "已无更多留言", "微信扫一扫关注该公众号",
    ]
    static let articleIPRegionTokens: Set<String> = [
        "北京", "上海", "天津", "重庆", "广东", "浙江", "江苏", "四川", "湖北", "湖南",
        "福建", "山东", "河南", "河北", "陕西", "安徽", "江西", "辽宁", "吉林", "黑龙江",
        "云南", "贵州", "广西", "山西", "甘肃", "海南", "内蒙古", "新疆", "西藏", "宁夏",
        "青海", "香港", "澳门", "台湾", "中国香港", "中国台湾", "中国澳门",
        "美国", "新加坡", "日本", "英国", "加拿大", "澳大利亚", "德国", "法国",
    ]

    static func isIgnoredUtilityTitle(_ title: String, lower: String) -> Bool {
        if ignoredUtilityExact.contains(title) || ignoredUtilityExact.contains(lower) {
            return true
        }
        return ignoredUtilityPrefixes.contains(where: { title.hasPrefix($0) || lower.hasPrefix($0) })
    }

    static func isExplicitFavoritesHeader(_ raw: String) -> Bool {
        let cleaned = WeChatText.singleLine(WeChatText.sanitize(raw, as: .title))
        let lower = cleaned.lowercased()
        if favoritesExactTitles.contains(cleaned) || favoritesExactTitles.contains(lower) {
            return true
        }
        return favoritesTitlePrefixes.contains(where: { cleaned.hasPrefix($0) || lower.hasPrefix($0) })
    }

    static func isExplicitArticleHeader(_ raw: String) -> Bool {
        let cleaned = WeChatText.singleLine(WeChatText.sanitize(raw, as: .title))
        let lower = cleaned.lowercased()
        if articleExactTitles.contains(cleaned) || articleExactTitles.contains(lower) {
            return true
        }
        return articleTitlePrefixes.contains(where: { cleaned.hasPrefix($0) || lower.hasPrefix($0) })
    }

    static func isAmbiguousFavoritesCategoryHeader(_ raw: String) -> Bool {
        let cleaned = WeChatText.singleLine(WeChatText.sanitize(raw, as: .title))
        let lower = cleaned.lowercased()
        return ambiguousFavoritesHeaders.contains(cleaned) || ambiguousFavoritesHeaders.contains(lower)
    }

    static func isStandaloneNoteWindowTitle(_ raw: String) -> Bool {
        let cleaned = WeChatText.singleLine(WeChatText.sanitize(raw, as: .title))
        let lower = cleaned.lowercased()
        return cleaned == "笔记" || lower == "notes" || lower == "note"
    }

    static func detectFavoritesSidebarRight(observations: [ObsItem], maxSidebarX: Double? = nil) -> Double? {
        let upperX = maxSidebarX ?? 0.24
        var candidates: [(key: String, x: Double, right: Double)] = []
        for raw in observations {
            guard raw.x < upperX, raw.y <= 0.91, let cleaned = raw.cleaned() else { continue }
            if let maxX = maxSidebarX, (cleaned.x + cleaned.w) > maxX + 0.02 { continue }
            let key = WeChatText.singleLine(cleaned.text).lowercased()
            if favoritesSidebarLabels.contains(key) {
                candidates.append((key, cleaned.x, cleaned.x + cleaned.w))
            }
        }
        guard !candidates.isEmpty else { return nil }
        let minX = candidates.map(\.x).min() ?? 0
        let column = candidates.filter { ($0.x - minX) <= 0.06 }
        let distinct = Set(column.map(\.key))
        guard distinct.count >= 2 else { return nil }
        let maxRight = column.map(\.right).max() ?? 0
        return min(maxSidebarX ?? 0.40, max(0.16, maxRight + 0.015))
    }

    func classifyWindowSurface(bundleIdentifier: String, title rawTitle: String) -> CapturedWindowSurface {
        let title = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = title.lowercased()

        // 1. WeChat Built-in Browser (`WeChatAppEx`)
        if bundleIdentifier == "com.tencent.flue.WeChatAppEx" {
            if Self.isIgnoredUtilityTitle(title, lower: lower) { return .ignore }
            if title == "小程序" || lower == "mini program" { return .miniProgram }
            if title == "视频号" || lower == "channels" { return .channelsVideo }
            if Self.momentsExactTitles.contains(title) || Self.momentsExactTitles.contains(lower) { return .moments }
            return .article
        }
        // 2. WeChat Mini Programs (`WeApp`)
        if bundleIdentifier == "com.tencent.flue.WeApp" {
            if Self.isIgnoredUtilityTitle(title, lower: lower) { return .ignore }
            return .miniProgram
        }
        // 3. Main WeChat application (`com.tencent.xinWeChat`)
        guard bundleIdentifier == "com.tencent.xinWeChat" else { return .ignore }

        if Self.isIgnoredUtilityTitle(title, lower: lower) {
            return .ignore
        }
        if Self.momentsExactTitles.contains(title) || Self.momentsExactTitles.contains(lower) {
            return .moments
        }
        if title == "视频号" || lower == "channels" {
            return .channelsVideo
        }
        if Self.favoritesExactTitles.contains(title) || Self.favoritesExactTitles.contains(lower)
            || Self.favoritesTitlePrefixes.contains(where: { title.hasPrefix($0) || lower.hasPrefix($0) })
        {
            return .favorites
        }
        if Self.articleExactTitles.contains(title) || Self.articleExactTitles.contains(lower)
            || Self.articleTitlePrefixes.contains(where: { title.hasPrefix($0) || lower.hasPrefix($0) })
            || lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mp.weixin.qq.com")
            || title.range(of: #"\s*[-|–—]\s*(微信|WeChat|公众号)$"#, options: .regularExpression) != nil
        {
            return .article
        }
        if title == "小程序" || lower == "mini program" {
            return .miniProgram
        }
        return .chat
    }

    static func genericWindowTitle(_ title: String) -> Bool {
        let clean = ChatAmbientPolicy.displayTitle(title)
        return title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || clean == "微信" || clean.lowercased() == "wechat"
    }

    /// A chat can be named "文章". Require separate publisher UI inside the reading pane.
    static func articleChrome(in observations: [ObsItem]) -> Bool {
        let controls: Set<String> = [
            "阅读原文", "轻触阅读原文", "在看", "写留言", "在默认浏览器中打开",
            "调整字体", "听全文", "预览时标签不可点", "微信扫一扫关注该公众号",
        ]
        guard !observations.contains(where: \.isGreen) else { return false }
        let labels = observations.compactMap { $0.cleaned()?.text }
        let matches = controls.intersection(labels)
        return matches.count >= 2 || (!matches.isEmpty && labels.contains {
            $0.range(of: #"20\d{2}\s*[-年/.]\s*\d{1,2}\s*[-月/.]\s*\d{1,2}"#,
                     options: .regularExpression) != nil
        })
    }

    static func enabled(_ surface: CapturedWindowSurface, _ policy: ChatAmbientPolicy) -> Bool {
        switch surface {
        case .chat: return policy.ambientOcrEnabled || policy.captureFavoritesEnabled || policy.captureArticlesEnabled
        case .moments: return policy.captureMomentsEnabled
        case .article: return policy.captureArticlesEnabled
        case .favorites: return policy.captureFavoritesEnabled
        case .channelsVideo: return policy.captureChannelsEnabled
        case .miniProgram: return policy.captureMiniProgramEnabled
        case .ignore: return false
        }
    }

    func routeCapturedImage(
        _ image: CGImage,
        surface: CapturedWindowSurface,
        windowTitle: String,
        genericTitle: Bool,
        paneLeft: Double,
        inputFloor: Double,
        window: UInt32,
        policy: ChatAmbientPolicy
    ) throws -> SurfaceCaptureOutcome {
        guard !isPaused() else { return .noCandidates }
        if surface == .chat {
            let (header, miss) = try diagnoseChatHeader(image, paneLeft: paneLeft, policy: policy,
                                                         nativeTitle: genericTitle ? nil : windowTitle)
            if genericTitle {
                if let header, Self.isExplicitFavoritesHeader(header.label) {
                    guard policy.captureFavoritesEnabled else { return .noCandidates }
                    let obs = try runVisionOCR(on: image, probeGreen: true)
                    guard !obs.contains(where: \.isGreen),
                          let sidebar = Self.detectFavoritesSidebarRight(observations: obs, maxSidebarX: paneLeft)
                    else { return .noCandidates }
                    stateLock.withLock { endChat() }
                    let favLeft = max(paneLeft, sidebar)
                    return prepareFavoriteEvents(
                        observations: obs,
                        windowTitle: header.label,
                        paneLeft: favLeft,
                        policy: policy,
                        window: window
                    )
                }
                if let header, Self.isExplicitArticleHeader(header.label) {
                    guard policy.captureArticlesEnabled, header.bodyTop > inputFloor else { return .noCandidates }
                    let area = CGRect(x: paneLeft, y: inputFloor, width: 1 - paneLeft,
                                      height: header.bodyTop - inputFloor)
                    let obs = try runVisionOCR(on: image, probeGreen: true, region: area)
                    guard Self.articleChrome(in: obs) else { return .noCandidates }
                    stateLock.withLock { endChat() }
                    return prepareArticleEvents(
                        observations: obs,
                        windowTitle: header.label,
                        paneLeft: paneLeft,
                        policy: policy,
                        window: window
                    )
                }
                let needsSidebarCheck = header.map { Self.isAmbiguousFavoritesCategoryHeader($0.label) } ?? true
                if needsSidebarCheck {
                    let obs = try runVisionOCR(on: image, probeGreen: true)
                    let hasGreenBubble = obs.contains(where: \.isGreen)
                    if !hasGreenBubble, let sidebarRight = Self.detectFavoritesSidebarRight(observations: obs, maxSidebarX: paneLeft) {
                        guard policy.captureFavoritesEnabled else { return .noCandidates }
                        stateLock.withLock { endChat() }
                        let favLeft = max(paneLeft, sidebarRight)
                        return prepareFavoriteEvents(
                            observations: obs,
                            windowTitle: header?.label ?? "全部收藏",
                            paneLeft: favLeft,
                            policy: policy,
                            window: window
                        )
                    }
                }
            } else if Self.isStandaloneNoteWindowTitle(windowTitle) {
                let matchesChatHeader = header.map {
                    ChatAmbientPolicy.canonicalSessionKey(for: WeChatText.sanitize($0.label, as: .ocrTitle))
                        == ChatAmbientPolicy.canonicalSessionKey(for: WeChatText.sanitize(windowTitle, as: .title))
                } ?? false
                if !matchesChatHeader {
                    guard policy.captureFavoritesEnabled else { return .noCandidates }
                    let obs = try runVisionOCR(on: image, probeGreen: true)
                    guard !obs.contains(where: \.isGreen) else { return .noCandidates }
                    stateLock.withLock { endChat() }
                    return prepareFavoriteEvents(
                        observations: obs,
                        windowTitle: windowTitle,
                        paneLeft: 0.02,
                        policy: policy,
                        window: window
                    )
                }
            }

            let proof = ChatWindowProof(image, window: window, paneLeft: paneLeft,
                                        inputFloor: inputFloor, nativeTitle: genericTitle ? nil : windowTitle)
            guard let header else {
                return try holdMissingTitle(image, proof: proof, paneLeft: paneLeft, inputFloor: inputFloor,
                    policy: policy, miss: miss ?? .unreadable, nativeTitle: genericTitle ? nil : windowTitle)
            }
            guard var built = try readChat(
                image,
                paneLeft: paneLeft,
                inputFloor: inputFloor,
                window: window,
                windowTitle: genericTitle ? nil : windowTitle,
                policy: policy,
                header: header
            ) else { return .noBody }
            built.protectUnresolved()
            return prepareChat(built, proof: proof, policy: policy, header: header)
        }

        stateLock.withLock { endChat() }
        let obs = try runVisionOCR(on: image, probeGreen: false)
        switch surface {
        case .moments:
            return prepareMomentEvents(observations: obs, policy: policy)
        case .article:
            return prepareArticleEvents(observations: obs, windowTitle: windowTitle, paneLeft: 0.01, policy: policy, window: window)
        case .favorites:
            return prepareFavoriteEvents(observations: obs, windowTitle: windowTitle, paneLeft: paneLeft, policy: policy, window: window)
        case .channelsVideo, .miniProgram:
            return prepareGenericSurfaceEvents(observations: obs, surface: surface, windowTitle: windowTitle, paneLeft: paneLeft, policy: policy)
        case .chat, .ignore:
            return .noCandidates
        }
    }

    static func isCJKOrCJKPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x4E00...0x9FFF, 0x3000...0x303F, 0xFF00...0xFFEF:
            return true
        default:
            return false
        }
    }

    static func joinWrappedText(_ parts: [String]) -> String {
        var result = ""
        for raw in parts {
            let piece = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else { continue }
            if result.isEmpty {
                result = piece
                continue
            }
            if let lastScalar = result.unicodeScalars.last,
               let firstScalar = piece.unicodeScalars.first,
               isCJKOrCJKPunctuation(lastScalar) && isCJKOrCJKPunctuation(firstScalar)
            {
                result += piece
            } else {
                result += " " + piece
            }
        }
        return result
    }

    static func cjkCharacterCount(_ text: String) -> Int {
        text.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF }.count
    }

    static func extractFirstURL(from text: String) -> String? {
        guard let r = text.range(of: #"https?://[^\s<>\"'`()\[\]{}\u4e00-\u9fff]+"#, options: .regularExpression) else {
            return nil
        }
        return String(text[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?)'\"`"))
    }

    static func mergeSurfaceRows(_ rawObs: [ObsItem], maxHorizontalGap: Double = 0.10) -> [ObsItem] {
        let sorted = rawObs.sorted { (-($0.y * 1000).rounded(), $0.x) < (-($1.y * 1000).rounded(), $1.x) }
        var lines: [ObsItem] = []
        for ob in sorted {
            if var prev = lines.last,
               abs(prev.y - ob.y) <= 0.014,
               ob.x >= prev.x,
               (ob.x - (prev.x + prev.w)) <= maxHorizontalGap
            {
                let gap = ob.x - (prev.x + prev.w)
                if gap <= 0.012,
                   let lastScalar = prev.text.unicodeScalars.last,
                   let firstScalar = ob.text.unicodeScalars.first,
                   isCJKOrCJKPunctuation(lastScalar) && isCJKOrCJKPunctuation(firstScalar)
                {
                    prev.text = "\(prev.text)\(ob.text)"
                } else {
                    prev.text = "\(prev.text) \(ob.text)".trimmingCharacters(in: .whitespaces)
                }
                prev.w = max(prev.w, (ob.x + ob.w) - prev.x)
                prev.h = max(prev.h, ob.h)
                lines[lines.count - 1] = prev
            } else {
                lines.append(ob)
            }
        }
        return lines.filter { OCRQuality.accepts($0.text) }
    }
}
