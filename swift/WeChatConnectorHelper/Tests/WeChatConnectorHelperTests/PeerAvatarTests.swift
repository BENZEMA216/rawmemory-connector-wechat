import AppKit
import CoreGraphics
import XCTest
@testable import WeChatConnectorHelper

/// Offline synthetic fixtures for peer avatar tile extraction and equivalence signatures.
/// No real user data, no persisted images or digests, no network, no live windows.
final class PeerAvatarTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor

    private struct RGB {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat

        static func hex(_ r: Int, _ g: Int, _ b: Int) -> RGB {
            RGB(r: CGFloat(r) / 255.0, g: CGFloat(g) / 255.0, b: CGFloat(b) / 255.0)
        }
    }

    private struct Theme {
        let sidebar: RGB
        let divider: RGB
        let canvas: RGB
        let peerBubble: RGB
        let selfBubble: RGB
        let quoteFill: RGB
        let textColor: NSColor
        let labelColor: NSColor

        static let light = Theme(
            sidebar: .hex(247, 247, 247),
            divider: .hex(229, 229, 229),
            canvas: .hex(243, 243, 243),
            peerBubble: .hex(255, 255, 255),
            selfBubble: .hex(149, 236, 105),
            quoteFill: .hex(230, 230, 230),
            textColor: .black,
            labelColor: NSColor(calibratedWhite: 0.56, alpha: 1.0)
        )

        static let dimmedLight = Theme(
            sidebar: .hex(235, 235, 235),
            divider: .hex(215, 215, 215),
            canvas: .hex(230, 230, 230),
            peerBubble: .hex(244, 244, 244),
            selfBubble: .hex(149, 236, 105),
            quoteFill: .hex(216, 216, 216),
            textColor: .black,
            labelColor: NSColor(calibratedWhite: 0.48, alpha: 1.0)
        )

        static let dark = Theme(
            sidebar: .hex(29, 29, 29),
            divider: .hex(44, 44, 44),
            canvas: .hex(25, 25, 25),
            peerBubble: .hex(44, 44, 44),
            selfBubble: .hex(38, 108, 67),
            quoteFill: .hex(34, 34, 34),
            textColor: .white,
            labelColor: NSColor(calibratedWhite: 0.48, alpha: 1.0)
        )
    }

    private enum TilePattern {
        case quadrants(RGB, RGB, RGB, RGB)
        case diagonal(RGB, RGB)
        case concentric(RGB, RGB, RGB)
        case stripes(RGB, RGB, horizontal: Bool)
        case monogram(bg: RGB, letter: String, fg: NSColor)
        case solid(RGB)
        case solidWithBorder(fill: RGB, border: RGB)
        case solidWithSpeck(fill: RGB, speck: RGB)
        case gentleGradient(base: Int, delta: Int)
    }

    private enum TileShape {
        case square
        case rounded(ratio: CGFloat)
        case circle
    }

    private struct TileSpec {
        let x: Int
        let yTop: Int
        let width: Int
        let height: Int
        let pattern: TilePattern
        let shape: TileShape

        init(
            x: Int,
            yTop: Int,
            size: Int,
            pattern: TilePattern,
            shape: TileShape = .rounded(ratio: 0.12)
        ) {
            self.x = x
            self.yTop = yTop
            self.width = size
            self.height = size
            self.pattern = pattern
            self.shape = shape
        }

        init(
            x: Int,
            yTop: Int,
            width: Int,
            height: Int,
            pattern: TilePattern,
            shape: TileShape = .square
        ) {
            self.x = x
            self.yTop = yTop
            self.width = width
            self.height = height
            self.pattern = pattern
            self.shape = shape
        }
    }

    private struct BoxSpec {
        let x: Int
        let yTop: Int
        let width: Int
        let height: Int
        let fill: RGB
        let text: String?
        let fontSize: CGFloat
        let textColor: NSColor?
        let padX: CGFloat
        let padY: CGFloat

        init(
            x: Int,
            yTop: Int,
            width: Int,
            height: Int,
            fill: RGB,
            text: String? = nil,
            fontSize: CGFloat = 28,
            textColor: NSColor? = nil,
            padX: CGFloat = 18,
            padY: CGFloat = 14
        ) {
            self.x = x
            self.yTop = yTop
            self.width = width
            self.height = height
            self.fill = fill
            self.text = text
            self.fontSize = fontSize
            self.textColor = textColor
            self.padX = padX
            self.padY = padY
        }
    }

    private struct TextSpec {
        let x: Int
        let yTop: Int
        let text: String
        let fontSize: CGFloat
        let color: NSColor
    }

    private func visionRect(
        x: CGFloat,
        yTop: CGFloat,
        width: CGFloat,
        height: CGFloat,
        canvasWidth: Int,
        canvasHeight: Int
    ) -> CGRect {
        let w = CGFloat(canvasWidth)
        let h = CGFloat(canvasHeight)
        return CGRect(
            x: x / w,
            y: (h - yTop - height) / h,
            width: width / w,
            height: height / h
        )
    }

    private func drawTile(_ tile: TileSpec, in ctx: CGContext, canvasHeight: Int) {
        let h = CGFloat(canvasHeight)
        let rect = CGRect(
            x: CGFloat(tile.x),
            y: h - CGFloat(tile.yTop) - CGFloat(tile.height),
            width: CGFloat(tile.width),
            height: CGFloat(tile.height)
        )
        ctx.saveGState()
        defer { ctx.restoreGState() }

        switch tile.shape {
        case .square:
            ctx.clip(to: rect)
        case .rounded(let ratio):
            let r = min(rect.width, rect.height) * ratio
            let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
            ctx.addPath(path)
            ctx.clip()
        case .circle:
            ctx.addEllipse(in: rect)
            ctx.clip()
        }

        func fill(_ c: RGB, _ r: CGRect) {
            ctx.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
            ctx.fill(r)
        }

        switch tile.pattern {
        case .quadrants(let tl, let tr, let bl, let br):
            let hw = rect.width / 2
            let hh = rect.height / 2
            fill(bl, CGRect(x: rect.minX, y: rect.minY, width: hw, height: hh))
            fill(br, CGRect(x: rect.minX + hw, y: rect.minY, width: rect.width - hw, height: hh))
            fill(tl, CGRect(x: rect.minX, y: rect.minY + hh, width: hw, height: rect.height - hh))
            fill(tr, CGRect(x: rect.minX + hw, y: rect.minY + hh, width: rect.width - hw, height: rect.height - hh))

        case .diagonal(let a, let b):
            fill(a, rect)
            ctx.setFillColor(red: b.r, green: b.g, blue: b.b, alpha: 1)
            ctx.beginPath()
            ctx.move(to: CGPoint(x: rect.minX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
            ctx.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            ctx.closePath()
            ctx.fillPath()

        case .concentric(let outer, let mid, let inner):
            fill(outer, rect)
            let midRect = rect.insetBy(dx: rect.width * 0.22, dy: rect.height * 0.22)
            ctx.setFillColor(red: mid.r, green: mid.g, blue: mid.b, alpha: 1)
            ctx.fillEllipse(in: midRect)
            let innerRect = rect.insetBy(dx: rect.width * 0.36, dy: rect.height * 0.36)
            ctx.setFillColor(red: inner.r, green: inner.g, blue: inner.b, alpha: 1)
            ctx.fill(innerRect)

        case .stripes(let a, let b, let horizontal):
            let bands = 4
            for i in 0..<bands {
                let c = i.isMultiple(of: 2) ? a : b
                if horizontal {
                    let y0 = rect.minY + rect.height * CGFloat(i) / CGFloat(bands)
                    let y1 = rect.minY + rect.height * CGFloat(i + 1) / CGFloat(bands)
                    fill(c, CGRect(x: rect.minX, y: y0, width: rect.width, height: y1 - y0))
                } else {
                    let x0 = rect.minX + rect.width * CGFloat(i) / CGFloat(bands)
                    let x1 = rect.minX + rect.width * CGFloat(i + 1) / CGFloat(bands)
                    fill(c, CGRect(x: x0, y: rect.minY, width: x1 - x0, height: rect.height))
                }
            }

        case .monogram(let bg, let letter, let fg):
            fill(bg, rect)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let fontSize = rect.height * 0.56
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .bold),
                .foregroundColor: fg,
            ]
            let size = (letter as NSString).size(withAttributes: attrs)
            let pt = NSPoint(
                x: rect.midX - size.width / 2,
                y: rect.midY - size.height / 2
            )
            (letter as NSString).draw(at: pt, withAttributes: attrs)

        case .solid(let c):
            fill(c, rect)

        case .solidWithBorder(let fillColor, let border):
            fill(border, rect)
            fill(fillColor, rect.insetBy(dx: 2, dy: 2))

        case .solidWithSpeck(let fillColor, let speck):
            fill(fillColor, rect)
            fill(speck, CGRect(x: rect.midX - 1, y: rect.midY - 1, width: 2, height: 2))

        case .gentleGradient(let base, let delta):
            let steps = max(1, tile.width)
            for col in 0..<steps {
                let v = CGFloat(base) + CGFloat(delta) * CGFloat(col) / CGFloat(max(1, steps - 1))
                let gray = max(0, min(1, v / 255.0))
                ctx.setFillColor(red: gray, green: gray, blue: gray, alpha: 1)
                ctx.fill(CGRect(x: rect.minX + CGFloat(col), y: rect.minY, width: 1, height: rect.height))
            }
        }
    }

    private func renderScene(
        width: Int = 3024,
        height: Int = 1898,
        sidebarWidth: Int = 718,
        headerHeight: Int = 120,
        composerHeight: Int = 240,
        theme: Theme = .light,
        tiles: [TileSpec] = [],
        boxes: [BoxSpec] = [],
        texts: [TextSpec] = []
    ) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let w = CGFloat(width)
        let h = CGFloat(height)
        let sideW = CGFloat(sidebarWidth)

        ctx.setFillColor(red: theme.canvas.r, green: theme.canvas.g, blue: theme.canvas.b, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        if sidebarWidth > 0 {
            ctx.setFillColor(red: theme.sidebar.r, green: theme.sidebar.g, blue: theme.sidebar.b, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: sideW, height: h))
            ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
            ctx.fill(CGRect(x: sideW - 1, y: 0, width: 2, height: h))
        }

        if headerHeight > 0 {
            ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
            ctx.fill(CGRect(x: sideW, y: h - CGFloat(headerHeight), width: w - sideW, height: 2))
        }
        if composerHeight > 0 {
            ctx.setFillColor(red: theme.divider.r, green: theme.divider.g, blue: theme.divider.b, alpha: 1)
            ctx.fill(CGRect(x: sideW, y: CGFloat(composerHeight), width: w - sideW, height: 2))
        }

        for box in boxes {
            let r = CGRect(
                x: CGFloat(box.x),
                y: h - CGFloat(box.yTop) - CGFloat(box.height),
                width: CGFloat(box.width),
                height: CGFloat(box.height)
            )
            ctx.setFillColor(red: box.fill.r, green: box.fill.g, blue: box.fill.b, alpha: 1)
            ctx.fill(r)
        }

        for tile in tiles {
            drawTile(tile, in: ctx, canvasHeight: height)
        }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

        for box in boxes {
            if let text = box.text {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: box.fontSize, weight: .regular),
                    .foregroundColor: box.textColor ?? theme.textColor,
                ]
                let ly = h - CGFloat(box.yTop) - box.padY - box.fontSize - 2
                (text as NSString).draw(at: NSPoint(x: CGFloat(box.x) + box.padX, y: ly), withAttributes: attrs)
            }
        }

        for label in texts {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: label.fontSize, weight: .regular),
                .foregroundColor: label.color,
            ]
            let ly = h - CGFloat(label.yTop) - label.fontSize - 2
            (label.text as NSString).draw(at: NSPoint(x: CGFloat(label.x), y: ly), withAttributes: attrs)
        }

        return try XCTUnwrap(ctx.makeImage())
    }

    private func croppedBodyBuffer(
        from image: CGImage,
        paneLeft: Double,
        inputFloor: Double,
        headerBottom: Double
    ) throws -> Sensor.RGBABuffer {
        let w = CGFloat(image.width)
        let h = CGFloat(image.height)
        let region = CGRect(x: paneLeft, y: inputFloor, width: 1.0 - paneLeft, height: headerBottom - inputFloor)
        let rect = CGRect(
            x: ceil(region.minX * w),
            y: ceil((1.0 - region.maxY) * h),
            width: floor(region.maxX * w) - ceil(region.minX * w),
            height: floor((1.0 - region.minY) * h) - ceil((1.0 - region.maxY) * h)
        )
        let crop = try XCTUnwrap(image.cropping(to: rect))
        let area = CGRect(
            x: rect.minX / w,
            y: 1.0 - rect.maxY / h,
            width: rect.width / w,
            height: rect.height / h
        )
        return try XCTUnwrap(Sensor.RGBABuffer(cgImage: crop, area: area))
    }

    private let patternAlpha = TilePattern.quadrants(
        .hex(42, 118, 210),
        .hex(235, 185, 58),
        .hex(52, 168, 96),
        .hex(214, 78, 72)
    )
    private let patternBeta = TilePattern.concentric(
        .hex(44, 76, 138),
        .hex(236, 128, 64),
        .hex(245, 245, 232)
    )
    private let patternGamma = TilePattern.diagonal(
        .hex(132, 62, 168),
        .hex(64, 192, 184)
    )

    // 1. Prompt's exact Retina 3024x1898 layout, cropped vs uncropped, scroll invariance, and text-box jitter
    func testRetinaLayoutCroppedScrollAndTextBoxJitterProduceEqualSignature() throws {
        let width = 3024
        let height = 1898
        let sidebar = 718
        let paneLeft = Double(sidebar) / Double(width)

        func makeScene(scrollY: Int, sidebarShift: Int = 0, theme: Theme = .light) throws -> (CGImage, Double, CGRect) {
            let side = sidebar + sidebarShift
            let img = try renderScene(
                width: width,
                height: height,
                sidebarWidth: side,
                theme: theme,
                tiles: [
                    TileSpec(x: side + 40, yTop: 394 + scrollY, size: 100, pattern: patternAlpha),
                ],
                boxes: [
                    BoxSpec(
                        x: side + 166,
                        yTop: 484 + scrollY,
                        width: 560,
                        height: 84,
                        fill: theme.peerBubble,
                        text: "Synthetic group message body line",
                        fontSize: 34,
                        padX: 26,
                        padY: 20
                    ),
                ],
                texts: [
                    TextSpec(x: side + 166, yTop: 398 + scrollY, text: "Member One", fontSize: 26, color: theme.labelColor),
                ]
            )
            let line = visionRect(
                x: CGFloat(side + 192),
                yTop: CGFloat(504 + scrollY),
                width: 490,
                height: 46,
                canvasWidth: width,
                canvasHeight: height
            )
            return (img, Double(side) / Double(width), line)
        }

        let (baseImg, basePane, baseLine) = try makeScene(scrollY: 0)
        let fullBuf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: baseImg))
        let baseAvatar = try XCTUnwrap(Sensor.peerAvatar(in: fullBuf, paneLeft: basePane, firstLine: baseLine))

        // Cropped body buffer (matching recognizeChat's ceil/floor crop transform)
        let croppedBuf = try croppedBodyBuffer(
            from: baseImg,
            paneLeft: basePane,
            inputFloor: 242.0 / Double(height),
            headerBottom: 1.0 - 122.0 / Double(height)
        )
        let croppedAvatar = try XCTUnwrap(Sensor.peerAvatar(in: croppedBuf, paneLeft: basePane, firstLine: baseLine))
        XCTAssertEqual(croppedAvatar, baseAvatar)

        // Modest & larger integer vertical scrolls (including odd pixel shifts)
        for dy in [-140, -17, 1, 37, 219, 480] {
            let (scrolledImg, p, line) = try makeScene(scrollY: dy)
            let buf = try croppedBodyBuffer(
                from: scrolledImg,
                paneLeft: p,
                inputFloor: 242.0 / Double(height),
                headerBottom: 1.0 - 122.0 / Double(height)
            )
            let av = try XCTUnwrap(Sensor.peerAvatar(in: buf, paneLeft: p, firstLine: line), "scroll dy=\(dy)")
            XCTAssertEqual(av, baseAvatar, "scroll dy=\(dy)")
        }

        // Horizontal sidebar resize shift
        for dx in [-80, 96] {
            let (shiftedImg, p, line) = try makeScene(scrollY: 45, sidebarShift: dx)
            let buf = try croppedBodyBuffer(
                from: shiftedImg,
                paneLeft: p,
                inputFloor: 242.0 / Double(height),
                headerBottom: 1.0 - 122.0 / Double(height)
            )
            let av = try XCTUnwrap(Sensor.peerAvatar(in: buf, paneLeft: p, firstLine: line), "sidebar dx=\(dx)")
            XCTAssertEqual(av, baseAvatar, "sidebar dx=\(dx)")
        }

        // Modest Vision OCR text-box jitter in x, y, width, height
        let jitters: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
            (-8, 0, 0, 0),
            (12, 0, 0, 0),
            (0, -10, 0, 0),
            (0, 14, 0, 0),
            (6, 8, -50, 6),
            (-6, -8, 80, -6),
        ]
        for (jx, jy, jw, jh) in jitters {
            let jittered = visionRect(
                x: 910 + jx,
                yTop: 504 + jy,
                width: 490 + jw,
                height: 46 + jh,
                canvasWidth: width,
                canvasHeight: height
            )
            let av = try XCTUnwrap(
                Sensor.peerAvatar(in: croppedBuf, paneLeft: paneLeft, firstLine: jittered),
                "jitter (\(jx),\(jy),\(jw),\(jh))"
            )
            XCTAssertEqual(av, baseAvatar, "jitter (\(jx),\(jy),\(jw),\(jh))")
        }

        // Rounded-corner avatar rendered on dark theme matches light theme (inset core excludes corner canvas)
        let (darkImg, darkPane, darkLine) = try makeScene(scrollY: 60, theme: .dark)
        let darkBuf = try croppedBodyBuffer(
            from: darkImg,
            paneLeft: darkPane,
            inputFloor: 242.0 / Double(height),
            headerBottom: 1.0 - 122.0 / Double(height)
        )
        let darkAvatar = try XCTUnwrap(Sensor.peerAvatar(in: darkBuf, paneLeft: darkPane, firstLine: darkLine))
        XCTAssertEqual(darkAvatar, baseAvatar)

        // Description/debugDescription must never leak raw bytes or digest hex
        XCTAssertEqual(String(describing: baseAvatar), "PeerAvatar")
        XCTAssertEqual(String(reflecting: baseAvatar), "PeerAvatar")
    }

    // 2. Multi-scale (1x small, 1x standard, 2x compact, 2x standard, 3x wide) across light, dimmed, and dark themes
    func testMultiScaleLightDarkAndWithWithoutNickname() throws {
        struct ScaleCase {
            let name: String
            let width: Int
            let height: Int
            let sidebar: Int
            let avatarInset: Int
            let avatarSize: Int
            let bubbleInset: Int
            let nicknameGap: Int
            let textHeight: Int
            let bubblePadX: Int
            let bubblePadY: Int
        }

        let scales: [ScaleCase] = [
            ScaleCase(name: "1x-small", width: 1000, height: 760, sidebar: 280, avatarInset: 18, avatarSize: 36, bubbleInset: 66, nicknameGap: 18, textHeight: 15, bubblePadX: 10, bubblePadY: 8),
            ScaleCase(name: "1x-retina-half", width: 1512, height: 949, sidebar: 359, avatarInset: 20, avatarSize: 50, bubbleInset: 83, nicknameGap: 45, textHeight: 23, bubblePadX: 13, bubblePadY: 10),
            ScaleCase(name: "2x-compact", width: 1040, height: 1200, sidebar: 460, avatarInset: 40, avatarSize: 72, bubbleInset: 154, nicknameGap: 28, textHeight: 26, bubblePadX: 16, bubblePadY: 14),
            ScaleCase(name: "2x-standard", width: 2000, height: 1800, sidebar: 560, avatarInset: 40, avatarSize: 76, bubbleInset: 136, nicknameGap: 42, textHeight: 30, bubblePadX: 18, bubblePadY: 14),
            ScaleCase(name: "2x-no-nickname", width: 2000, height: 1800, sidebar: 560, avatarInset: 40, avatarSize: 80, bubbleInset: 136, nicknameGap: 0, textHeight: 30, bubblePadX: 18, bubblePadY: 14),
            ScaleCase(name: "3x-wide", width: 3840, height: 2400, sidebar: 900, avatarInset: 56, avatarSize: 132, bubbleInset: 224, nicknameGap: 68, textHeight: 54, bubblePadX: 28, bubblePadY: 22),
        ]

        let themes: [(String, Theme)] = [("light", .light), ("dimmed", .dimmedLight), ("dark", .dark)]

        for sc in scales {
            for (themeName, theme) in themes {
                let paneLeft = Double(sc.sidebar) / Double(sc.width)
                let baseY = 220
                let bubbleY = baseY + sc.nicknameGap
                let bubbleH = sc.textHeight + sc.bubblePadY * 2
                let bubbleW = max(160, sc.avatarSize * 4)

                func extract(pattern: TilePattern, scrollY: Int, withRoleBadge: Bool = false) throws -> Sensor.PeerAvatar {
                    var boxes: [BoxSpec] = [
                        BoxSpec(
                            x: sc.sidebar + sc.bubbleInset,
                            yTop: bubbleY + scrollY,
                            width: bubbleW,
                            height: bubbleH,
                            fill: theme.peerBubble,
                            text: "Synthetic reply",
                            fontSize: CGFloat(sc.textHeight - 2),
                            padX: CGFloat(sc.bubblePadX),
                            padY: CGFloat(sc.bubblePadY)
                        ),
                    ]
                    if withRoleBadge && sc.nicknameGap >= sc.avatarSize / 2 {
                        let badgeFill: RGB = themeName == "dark" ? .hex(58, 58, 58) : .hex(235, 165, 55)
                        boxes.append(BoxSpec(
                            x: sc.sidebar + sc.bubbleInset,
                            yTop: baseY + scrollY,
                            width: max(36, sc.avatarSize * 4 / 5),
                            height: max(14, sc.avatarSize * 34 / 100),
                            fill: badgeFill
                        ))
                    }
                    let img = try renderScene(
                        width: sc.width,
                        height: sc.height,
                        sidebarWidth: sc.sidebar,
                        headerHeight: 80,
                        composerHeight: 120,
                        theme: theme,
                        tiles: [
                            TileSpec(x: sc.sidebar + sc.avatarInset, yTop: baseY + scrollY, size: sc.avatarSize, pattern: pattern),
                        ],
                        boxes: boxes
                    )
                    let buf = try croppedBodyBuffer(
                        from: img,
                        paneLeft: paneLeft,
                        inputFloor: 122.0 / Double(sc.height),
                        headerBottom: 1.0 - 82.0 / Double(sc.height)
                    )
                    let firstLine = visionRect(
                        x: CGFloat(sc.sidebar + sc.bubbleInset + sc.bubblePadX),
                        yTop: CGFloat(bubbleY + sc.bubblePadY + scrollY),
                        width: CGFloat(bubbleW - sc.bubblePadX * 2),
                        height: CGFloat(sc.textHeight),
                        canvasWidth: sc.width,
                        canvasHeight: sc.height
                    )
                    return try XCTUnwrap(
                        Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine),
                        "\(sc.name)/\(themeName) scroll=\(scrollY) badge=\(withRoleBadge)"
                    )
                }

                let a1 = try extract(pattern: patternAlpha, scrollY: 0, withRoleBadge: false)
                let a2 = try extract(pattern: patternAlpha, scrollY: 53, withRoleBadge: true)
                let b1 = try extract(pattern: patternBeta, scrollY: 0, withRoleBadge: false)
                XCTAssertEqual(a1, a2, "\(sc.name)/\(themeName)")
                XCTAssertNotEqual(a1, b1, "\(sc.name)/\(themeName)")
            }
        }
    }

    // 3. Distinctive different avatars (including subtle variations, rotations, monograms) must never collide
    func testDistinctAvatarsProduceUniqueSignatures() throws {
        let width = 1800
        let height = 1200
        let sidebar = 460
        let paneLeft = Double(sidebar) / Double(width)

        let patterns: [TilePattern] = [
            patternAlpha,
            // Rotated quadrant colors (exact same color histogram, different spatial layout)
            .quadrants(.hex(235, 185, 58), .hex(214, 78, 72), .hex(42, 118, 210), .hex(52, 168, 96)),
            // Slightly shifted palette in one quadrant only
            .quadrants(.hex(52, 118, 210), .hex(235, 185, 58), .hex(52, 168, 96), .hex(214, 78, 72)),
            patternBeta,
            patternGamma,
            .diagonal(.hex(64, 192, 184), .hex(132, 62, 168)),
            .stripes(.hex(50, 90, 160), .hex(230, 210, 160), horizontal: true),
            .stripes(.hex(50, 90, 160), .hex(230, 210, 160), horizontal: false),
            .monogram(bg: .hex(56, 108, 178), letter: "A", fg: .white),
            .monogram(bg: .hex(56, 108, 178), letter: "B", fg: .white),
            .monogram(bg: .hex(178, 76, 68), letter: "A", fg: .white),
        ]

        var signatures: [Sensor.PeerAvatar] = []
        for (idx, pattern) in patterns.enumerated() {
            let img = try renderScene(
                width: width,
                height: height,
                sidebarWidth: sidebar,
                tiles: [
                    TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: pattern),
                ],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 300, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Hello", fontSize: 28),
                ]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            let line = visionRect(x: CGFloat(sidebar + 162), yTop: 314, width: 340, height: 34, canvasWidth: width, canvasHeight: height)
            let sig = try XCTUnwrap(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: line), "pattern \(idx)")
            signatures.append(sig)
        }

        XCTAssertEqual(Set(signatures).count, patterns.count, "All distinct synthetic avatars must hash distinctly")
    }

    // 4. No-avatar and flat / generic solid tiles (square, rounded, circular, thin border, speck, gentle gradient)
    func testNoAvatarAndGenericFlatTilesAreRejected() throws {
        let width = 2000
        let height = 1400
        let sidebar = 520
        let paneLeft = Double(sidebar) / Double(width)
        let firstLine = visionRect(x: CGFloat(sidebar + 162), yTop: 314, width: 380, height: 32, canvasWidth: width, canvasHeight: height)

        // No avatar in light and dark mode
        for theme in [Theme.light, .dark] {
            let img = try renderScene(
                width: width,
                height: height,
                sidebarWidth: sidebar,
                theme: theme,
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 300, width: 420, height: 64, fill: theme.peerBubble, text: "No avatar here", fontSize: 28),
                ]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine))
        }

        // Generic solid / flat / near-flat tiles must be rejected
        let flatSpecs: [(String, TileSpec)] = [
            ("solid-blue-square", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solid(.hex(64, 128, 210)), shape: .square)),
            ("solid-blue-rounded", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solid(.hex(64, 128, 210)), shape: .rounded(ratio: 0.14))),
            ("solid-gray-circle", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solid(.hex(150, 150, 150)), shape: .circle)),
            ("solid-white-rounded", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solid(.hex(255, 255, 255)), shape: .rounded(ratio: 0.12))),
            ("solid-with-border", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solidWithBorder(fill: .hex(90, 130, 175), border: .hex(40, 60, 80)), shape: .square)),
            ("solid-with-speck", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .solidWithSpeck(fill: .hex(90, 130, 175), speck: .hex(255, 255, 255)), shape: .square)),
            ("gentle-gradient", TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: .gentleGradient(base: 112, delta: 14), shape: .rounded(ratio: 0.12))),
        ]

        for (label, spec) in flatSpecs {
            let img = try renderScene(
                width: width,
                height: height,
                sidebarWidth: sidebar,
                tiles: [spec],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 300, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Flat tile check", fontSize: 28),
                ]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), label)
        }
    }

    // 5. Shifted, clipped, partial, and non-square tiles must be rejected
    func testShiftedClippedAndPartialTilesAreRejected() throws {
        let width = 3024
        let height = 1898
        let sidebar = 718
        let paneLeft = Double(sidebar) / Double(width)
        let firstLine = visionRect(x: 910, yTop: 504, width: 480, height: 46, canvasWidth: width, canvasHeight: height)
        let peerBox = BoxSpec(x: 884, yTop: 484, width: 540, height: 84, fill: Theme.light.peerBubble, text: "Target peer bubble", fontSize: 34, padX: 26, padY: 20)

        // 5A. Shifted too far upward (avatar bottom 80px above firstLine top)
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: 758, yTop: 320, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), "shifted too high")
        }

        // 5B. Shifted too far downward (avatar top below firstLine top)
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: 758, yTop: 540, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), "shifted too low")
        }

        // 5C. Shifted right touching/merging into bubble
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: 786, yTop: 440, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), "touching bubble")
        }

        // 5D. Shifted left touching sidebar divider
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: sidebar, yTop: 394, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), "touching sidebar divider")
        }

        // 5E. Top-clipped at cropped rgba top boundary (avatar starts above headerBottom)
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                headerHeight: 420,
                tiles: [TileSpec(x: 758, yTop: 394, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let cropped = try croppedBodyBuffer(
                from: img,
                paneLeft: paneLeft,
                inputFloor: 242.0 / Double(height),
                headerBottom: 1.0 - 422.0 / Double(height)
            )
            XCTAssertNil(Sensor.peerAvatar(in: cropped, paneLeft: paneLeft, firstLine: firstLine), "top-clipped at crop edge")
        }

        // 5F. Bottom-clipped at cropped rgba bottom boundary
        do {
            let lowBubble = BoxSpec(x: 884, yTop: 1580, width: 540, height: 84, fill: Theme.light.peerBubble, text: "Near composer", fontSize: 34, padX: 26, padY: 20)
            let lowLine = visionRect(x: 910, yTop: 1600, width: 480, height: 46, canvasWidth: width, canvasHeight: height)
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                composerHeight: 240,
                tiles: [TileSpec(x: 758, yTop: 1580, size: 100, pattern: patternAlpha)],
                boxes: [lowBubble]
            )
            let cropped = try croppedBodyBuffer(
                from: img,
                paneLeft: paneLeft,
                inputFloor: 242.0 / Double(height),
                headerBottom: 1.0 - 122.0 / Double(height)
            )
            XCTAssertNil(Sensor.peerAvatar(in: cropped, paneLeft: paneLeft, firstLine: lowLine), "bottom-clipped at crop edge")
        }

        // 5G. Left-clipped by tight horizontal crop cutting into the avatar
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: 758, yTop: 394, size: 100, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let leftClipped = try croppedBodyBuffer(
                from: img,
                paneLeft: 780.0 / Double(width),
                inputFloor: 242.0 / Double(height),
                headerBottom: 1.0 - 122.0 / Double(height)
            )
            XCTAssertNil(Sensor.peerAvatar(in: leftClipped, paneLeft: paneLeft, firstLine: firstLine), "left-clipped")
        }

        // 5H. Non-square partial slice cleanly isolated on canvas (100x78)
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: 758, yTop: 416, width: 100, height: 78, pattern: patternAlpha)],
                boxes: [peerBox]
            )
            let buf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
            XCTAssertNil(Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine), "non-square partial slice")
        }
    }

    // 6. Adjacent speakers, adjacent media/stickers/voice, self bubbles, quote pills, and ambiguous gutter tiles
    func testAdjacentSpeakersMediaSelfBubblesAndAmbiguousTiles() throws {
        let width = 2200
        let height = 1800
        let sidebar = 560
        let paneLeft = Double(sidebar) / Double(width)

        // 6A. Three vertically stacked speakers A, B, C -> selects ONLY B's avatar
        let isolatedBImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [TileSpec(x: sidebar + 40, yTop: 420, size: 80, pattern: patternBeta)],
            boxes: [BoxSpec(x: sidebar + 144, yTop: 460, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Speaker B", fontSize: 28)]
        )
        let lineB = visionRect(x: CGFloat(sidebar + 162), yTop: 474, width: 340, height: 32, canvasWidth: width, canvasHeight: height)
        let expectedB = try XCTUnwrap(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: isolatedBImg)), paneLeft: paneLeft, firstLine: lineB))

        let stackedImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: patternAlpha),
                TileSpec(x: sidebar + 40, yTop: 420, size: 80, pattern: patternBeta),
                TileSpec(x: sidebar + 40, yTop: 556, size: 80, pattern: patternGamma),
            ],
            boxes: [
                BoxSpec(x: sidebar + 144, yTop: 280, width: 380, height: 64, fill: Theme.light.peerBubble, text: "Speaker A", fontSize: 28),
                BoxSpec(x: sidebar + 144, yTop: 460, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Speaker B", fontSize: 28),
                BoxSpec(x: sidebar + 144, yTop: 576, width: 380, height: 64, fill: Theme.light.peerBubble, text: "Speaker C", fontSize: 28),
            ]
        )
        let stackedBuf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: stackedImg))
        let lineA = visionRect(x: CGFloat(sidebar + 162), yTop: 294, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
        let lineC = visionRect(x: CGFloat(sidebar + 162), yTop: 590, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
        let gotA = try XCTUnwrap(Sensor.peerAvatar(in: stackedBuf, paneLeft: paneLeft, firstLine: lineA))
        let gotB = try XCTUnwrap(Sensor.peerAvatar(in: stackedBuf, paneLeft: paneLeft, firstLine: lineB))
        let gotC = try XCTUnwrap(Sensor.peerAvatar(in: stackedBuf, paneLeft: paneLeft, firstLine: lineC))
        XCTAssertEqual(gotB, expectedB)
        XCTAssertEqual(Set([gotA, gotB, gotC]).count, 3)

        // 6B. Speaker A (tightly above, with bubble & avatar) + Speaker B (NO avatar!) + Speaker C (below, with avatar) -> MUST NOT steal A or C
        let stealBubbleImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 40, yTop: 340, size: 80, pattern: patternAlpha),
                TileSpec(x: sidebar + 40, yTop: 540, size: 80, pattern: patternGamma),
            ],
            boxes: [
                // Speaker A's 1-line bubble (340..404) tightly above Speaker B's bubble (422..486)
                BoxSpec(x: sidebar + 144, yTop: 340, width: 280, height: 64, fill: Theme.light.peerBubble, text: "Speaker A short", fontSize: 28),
                BoxSpec(x: sidebar + 144, yTop: 422, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Speaker B no avatar", fontSize: 28),
                BoxSpec(x: sidebar + 144, yTop: 540, width: 340, height: 64, fill: Theme.light.peerBubble, text: "Speaker C", fontSize: 28),
            ]
        )
        let lineBNoAvatar = visionRect(x: CGFloat(sidebar + 162), yTop: 436, width: 360, height: 32, canvasWidth: width, canvasHeight: height)
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: stealBubbleImg)), paneLeft: paneLeft, firstLine: lineBNoAvatar),
            "Must not steal Speaker A's avatar across Speaker A's bubble"
        )

        // 6C. Speaker A sent a compact sticker/media box above Speaker B (NO avatar) -> MUST NOT steal A's avatar
        let stickerImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 40, yTop: 340, size: 80, pattern: patternAlpha),
                TileSpec(x: sidebar + 144, yTop: 356, size: 60, pattern: patternBeta, shape: .square),
            ],
            boxes: [
                BoxSpec(x: sidebar + 144, yTop: 432, width: 420, height: 64, fill: Theme.light.peerBubble, text: "After sticker no avatar", fontSize: 28),
            ]
        )
        let lineAfterSticker = visionRect(x: CGFloat(sidebar + 162), yTop: 446, width: 360, height: 32, canvasWidth: width, canvasHeight: height)
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: stickerImg)), paneLeft: paneLeft, firstLine: lineAfterSticker),
            "Must not steal previous speaker's avatar across an intervening sticker"
        )

        // 6D. Square sticker/media box sitting in message column (no avatar in gutter) -> MUST NOT be picked as avatar
        let mediaOnlyImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 144, yTop: 340, size: 80, pattern: patternAlpha, shape: .square),
            ],
            boxes: [
                BoxSpec(x: sidebar + 144, yTop: 432, width: 420, height: 64, fill: Theme.light.peerBubble, text: "Below media no avatar", fontSize: 28),
            ]
        )
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: mediaOnlyImg)), paneLeft: paneLeft, firstLine: lineAfterSticker),
            "Must not mistake message-column media for left-gutter avatar"
        )

        // 6E. Right-side green self bubble (even with a peer avatar at the same height on the left) -> nil
        let selfImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 40, yTop: 340, size: 80, pattern: patternAlpha),
                TileSpec(x: width - 120, yTop: 340, size: 80, pattern: patternBeta),
            ],
            boxes: [
                BoxSpec(x: width - 540, yTop: 356, width: 400, height: 64, fill: Theme.light.selfBubble, text: "Self green reply", fontSize: 28),
            ]
        )
        let selfLine = visionRect(x: CGFloat(width - 522), yTop: 370, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: selfImg)), paneLeft: paneLeft, firstLine: selfLine),
            "Green self bubble must never yield a peer avatar"
        )

        // 6F. Light-mode muted quote pill directly below a peer reply -> nil
        let quoteImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 40, yTop: 320, size: 80, pattern: patternAlpha),
            ],
            boxes: [
                BoxSpec(x: sidebar + 144, yTop: 340, width: 320, height: 64, fill: Theme.light.peerBubble, text: "Main reply", fontSize: 28),
                BoxSpec(x: sidebar + 144, yTop: 414, width: 360, height: 46, fill: Theme.light.quoteFill, text: "Quoted text", fontSize: 22, padX: 14, padY: 10),
            ]
        )
        let quoteLine = visionRect(x: CGFloat(sidebar + 158), yTop: 424, width: 280, height: 24, canvasWidth: width, canvasHeight: height)
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: quoteImg)), paneLeft: paneLeft, firstLine: quoteLine),
            "Quote pill must not produce a peer avatar"
        )

        // 6G. Two side-by-side square tiles in a wide gutter (ambiguous) -> nil
        let ambiguousImg = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [
                TileSpec(x: sidebar + 18, yTop: 340, size: 64, pattern: patternAlpha),
                TileSpec(x: sidebar + 92, yTop: 340, size: 64, pattern: patternBeta),
            ],
            boxes: [
                BoxSpec(x: sidebar + 184, yTop: 356, width: 400, height: 64, fill: Theme.light.peerBubble, text: "Ambiguous gutter", fontSize: 28),
            ]
        )
        let ambiguousLine = visionRect(x: CGFloat(sidebar + 202), yTop: 370, width: 340, height: 32, canvasWidth: width, canvasHeight: height)
        XCTAssertNil(
            Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: ambiguousImg)), paneLeft: paneLeft, firstLine: ambiguousLine),
            "Ambiguous side-by-side gutter tiles must fail closed"
        )
    }

    // 7. Invalid and nonfinite bounds must always return nil cleanly
    func testInvalidAndNonfiniteBoundsReturnNil() throws {
        let width = 1600
        let height = 1000
        let sidebar = 400
        let paneLeft = Double(sidebar) / Double(width)
        let img = try renderScene(
            width: width, height: height, sidebarWidth: sidebar,
            tiles: [TileSpec(x: sidebar + 40, yTop: 260, size: 76, pattern: patternAlpha)],
            boxes: [BoxSpec(x: sidebar + 140, yTop: 296, width: 360, height: 60, fill: Theme.light.peerBubble, text: "Valid line", fontSize: 26)]
        )
        let validBuf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img))
        let validLine = visionRect(x: CGFloat(sidebar + 158), yTop: 310, width: 280, height: 30, canvasWidth: width, canvasHeight: height)
        XCTAssertNotNil(Sensor.peerAvatar(in: validBuf, paneLeft: paneLeft, firstLine: validLine))

        // Invalid paneLeft values
        let badPaneLefts: [Double] = [
            .nan, .infinity, -.infinity, -0.01, 1.0, 1.5, Double(validLine.minX), Double(validLine.maxX),
        ]
        for bad in badPaneLefts {
            XCTAssertNil(Sensor.peerAvatar(in: validBuf, paneLeft: bad, firstLine: validLine), "paneLeft=\(bad)")
        }

        // Invalid firstLine rects
        let badLines: [CGRect] = [
            .null,
            .zero,
            .infinite,
            CGRect(x: CGFloat.nan, y: 0.5, width: 0.2, height: 0.03),
            CGRect(x: 0.35, y: CGFloat.nan, width: 0.2, height: 0.03),
            CGRect(x: 0.35, y: 0.5, width: CGFloat.infinity, height: 0.03),
            CGRect(x: 0.35, y: 0.5, width: 0.2, height: -CGFloat.infinity),
            CGRect(x: 0.35, y: 0.5, width: -0.1, height: 0.03),
            CGRect(x: 0.35, y: 0.5, width: 0.2, height: -0.03),
            CGRect(x: -0.1, y: 0.5, width: 0.2, height: 0.03),
            CGRect(x: 0.9, y: 0.5, width: 0.2, height: 0.03),
            CGRect(x: 0.35, y: -0.1, width: 0.2, height: 0.03),
            CGRect(x: 0.35, y: 0.99, width: 0.2, height: 0.03),
            CGRect(x: 0.35, y: 0.5, width: 0.2, height: 0.001), // degenerate 1px tall
        ]
        for (idx, bad) in badLines.enumerated() {
            XCTAssertNil(Sensor.peerAvatar(in: validBuf, paneLeft: paneLeft, firstLine: bad), "badLine \(idx)")
        }

        // Invalid rgba.area rects
        let badAreas: [CGRect] = [
            .null,
            .zero,
            .infinite,
            CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1),
            CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 1),
            CGRect(x: 0, y: 0, width: -0.5, height: 1),
            CGRect(x: -0.2, y: 0, width: 1, height: 1),
            CGRect(x: 0.5, y: 0, width: 0.8, height: 1),
            // Valid area that does not contain firstLine vertically
            CGRect(x: paneLeft, y: 0.05, width: 1.0 - paneLeft, height: 0.20),
        ]
        for (idx, area) in badAreas.enumerated() {
            let badBuf = try XCTUnwrap(Sensor.RGBABuffer(cgImage: img, area: area))
            XCTAssertNil(Sensor.peerAvatar(in: badBuf, paneLeft: paneLeft, firstLine: validLine), "badArea \(idx)")
        }
    }

    // 8. Adversarial visual cases: white-backed emblem on light canvas, sidebar distractor, flat below distinctive,
    //    short 1-char bubble above no-avatar, dark quote pill, bubble pointer tail, and real Vision OCR boxes
    func testAdversarialVisualCasesAndRealVisionBoxes() throws {
        let width = 2200
        let height = 1800
        let sidebar = 560
        let paneLeft = Double(sidebar) / Double(width)

        // 8A. White-background monogram avatar on light (#F3F3F3) and very light (#F7F7F7) canvas
        for bg in [RGB.hex(243, 243, 243), RGB.hex(247, 247, 247)] {
            let lightTheme = Theme(
                sidebar: .hex(247, 247, 247),
                divider: .hex(229, 229, 229),
                canvas: bg,
                peerBubble: .hex(255, 255, 255),
                selfBubble: .hex(149, 236, 105),
                quoteFill: .hex(230, 230, 230),
                textColor: .black,
                labelColor: NSColor(calibratedWhite: 0.54, alpha: 1.0)
            )
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar, theme: lightTheme,
                tiles: [
                    TileSpec(x: sidebar + 40, yTop: 320, size: 80, pattern: .monogram(bg: .hex(255, 255, 255), letter: "K", fg: .black)),
                ],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 360, width: 380, height: 64, fill: lightTheme.peerBubble, text: "White avatar check", fontSize: 28),
                ]
            )
            let line = visionRect(x: CGFloat(sidebar + 162), yTop: 374, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
            XCTAssertNotNil(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: img)), paneLeft: paneLeft, firstLine: line))
        }

        // 8B. Sidebar avatar at same Y as a no-avatar peer bubble must never leak across paneLeft
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: sidebar - 104, yTop: 320, size: 80, pattern: patternAlpha)],
                boxes: [BoxSpec(x: sidebar + 144, yTop: 360, width: 380, height: 64, fill: Theme.light.peerBubble, text: "No peer avatar", fontSize: 28)]
            )
            let line = visionRect(x: CGFloat(sidebar + 162), yTop: 374, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
            XCTAssertNil(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: img)), paneLeft: paneLeft, firstLine: line))
        }

        // 8C. Flat solid avatar on target Speaker B directly below distinctive avatar on Speaker A must NOT steal A
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [
                    TileSpec(x: sidebar + 40, yTop: 260, size: 80, pattern: patternAlpha),
                    TileSpec(x: sidebar + 40, yTop: 356, size: 80, pattern: .solid(.hex(80, 140, 210))),
                ],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 370, width: 380, height: 64, fill: Theme.light.peerBubble, text: "Flat target bubble", fontSize: 28),
                ]
            )
            let line = visionRect(x: CGFloat(sidebar + 162), yTop: 384, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
            XCTAssertNil(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: img)), paneLeft: paneLeft, firstLine: line))
        }

        // 8D. Ultra-short 1-char peer bubble from Speaker A tightly above no-avatar Speaker B on Retina scale -> nil
        do {
            let rw = 3024, rh = 1898, rside = 718
            let rPane = Double(rside) / Double(rw)
            let img = try renderScene(
                width: rw, height: rh, sidebarWidth: rside,
                tiles: [TileSpec(x: rside + 40, yTop: 394, size: 100, pattern: patternAlpha)],
                boxes: [
                    BoxSpec(x: rside + 166, yTop: 394, width: 58, height: 64, fill: Theme.light.peerBubble, text: "好", fontSize: 32, padX: 12, padY: 14),
                    BoxSpec(x: rside + 166, yTop: 484, width: 500, height: 84, fill: Theme.light.peerBubble, text: "After short one-char bubble", fontSize: 34, padX: 26, padY: 20),
                ]
            )
            let line = visionRect(x: CGFloat(rside + 192), yTop: 504, width: 440, height: 46, canvasWidth: rw, canvasHeight: rh)
            XCTAssertNil(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: img)), paneLeft: rPane, firstLine: line))
        }

        // 8E. Dark-mode quote pill below a peer bubble -> nil
        do {
            let img = try renderScene(
                width: width, height: height, sidebarWidth: sidebar, theme: .dark,
                tiles: [TileSpec(x: sidebar + 40, yTop: 320, size: 80, pattern: patternAlpha)],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 340, width: 320, height: 64, fill: Theme.dark.peerBubble, text: "Dark reply", fontSize: 28),
                    BoxSpec(x: sidebar + 144, yTop: 414, width: 340, height: 46, fill: Theme.dark.quoteFill, text: "Dark quote", fontSize: 22, padX: 14, padY: 10),
                ]
            )
            let quoteLine = visionRect(x: CGFloat(sidebar + 158), yTop: 424, width: 280, height: 24, canvasWidth: width, canvasHeight: height)
            XCTAssertNil(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: img)), paneLeft: paneLeft, firstLine: quoteLine))
        }

        // 8F. Peer bubble with a protruding left pointer tail still extracts exact avatar signature
        do {
            let baseImg = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: sidebar + 40, yTop: 320, size: 80, pattern: patternAlpha)],
                boxes: [BoxSpec(x: sidebar + 144, yTop: 360, width: 380, height: 64, fill: Theme.light.peerBubble, text: "Pointer tail test", fontSize: 28)]
            )
            let tailImg = try renderScene(
                width: width, height: height, sidebarWidth: sidebar,
                tiles: [TileSpec(x: sidebar + 40, yTop: 320, size: 80, pattern: patternAlpha)],
                boxes: [
                    BoxSpec(x: sidebar + 144, yTop: 360, width: 380, height: 64, fill: Theme.light.peerBubble, text: "Pointer tail test", fontSize: 28),
                    // 12px left pointer tail protruding from bubble left edge
                    BoxSpec(x: sidebar + 132, yTop: 374, width: 14, height: 14, fill: Theme.light.peerBubble),
                ]
            )
            let line = visionRect(x: CGFloat(sidebar + 162), yTop: 374, width: 320, height: 32, canvasWidth: width, canvasHeight: height)
            let expected = try XCTUnwrap(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: baseImg)), paneLeft: paneLeft, firstLine: line))
            let actual = try XCTUnwrap(Sensor.peerAvatar(in: try XCTUnwrap(Sensor.RGBABuffer(cgImage: tailImg)), paneLeft: paneLeft, firstLine: line))
            XCTAssertEqual(actual, expected)
        }

        // 8G. Real Apple Vision OCR boxes (including short lowercase "ok") on cropped scrolled frames
        let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory, baseURL: URL(string: "http://127.0.0.1:1")!)
        let sensor = Sensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })
        func runVisionPair(scrollY: Int, theme: Theme) throws -> (Sensor.PeerAvatar, Sensor.PeerAvatar) {
            let img = try renderScene(
                width: 3024, height: 1898, sidebarWidth: 718, theme: theme,
                tiles: [
                    TileSpec(x: 758, yTop: 394 + scrollY, size: 100, pattern: patternAlpha),
                    TileSpec(x: 758, yTop: 650 + scrollY, size: 100, pattern: patternBeta),
                ],
                boxes: [
                    BoxSpec(x: 884, yTop: 484 + scrollY, width: 140, height: 80, fill: theme.peerBubble, text: "ok", fontSize: 32, padX: 26, padY: 20),
                    BoxSpec(x: 884, yTop: 740 + scrollY, width: 520, height: 84, fill: theme.peerBubble, text: "Confirming synthetic Vision box", fontSize: 34, padX: 26, padY: 20),
                ],
                texts: [
                    TextSpec(x: 884, yTop: 398 + scrollY, text: "Sender One", fontSize: 24, color: theme.labelColor),
                    TextSpec(x: 884, yTop: 654 + scrollY, text: "Sender Two", fontSize: 24, color: theme.labelColor),
                ]
            )
            let p = sensor.detectPaneLeft(cgImage: img, hasSidebar: true)
            let region = CGRect(x: p, y: 244.0 / 1898.0, width: 1.0 - p, height: (1898.0 - 124.0 - 244.0) / 1898.0)
            let (obs, rgbaOpt) = try sensor.runVisionOCRWithBuffer(on: img, probeGreen: true, region: region)
            let rgba = try XCTUnwrap(rgbaOpt)
            let okObs = try XCTUnwrap(obs.first { $0.text.lowercased() == "ok" }, "Vision obs: \(obs.map(\.text))")
            let msgObs = try XCTUnwrap(obs.first { $0.text.contains("Confirming") }, "Vision obs: \(obs.map(\.text))")
            let av1 = try XCTUnwrap(Sensor.peerAvatar(in: rgba, paneLeft: p, firstLine: CGRect(x: okObs.x, y: okObs.y, width: okObs.w, height: okObs.h)))
            let av2 = try XCTUnwrap(Sensor.peerAvatar(in: rgba, paneLeft: p, firstLine: CGRect(x: msgObs.x, y: msgObs.y, width: msgObs.w, height: msgObs.h)))
            return (av1, av2)
        }
        let (vLightA, vLightB) = try runVisionPair(scrollY: 0, theme: .light)
        let (vScrollA, vScrollB) = try runVisionPair(scrollY: 97, theme: .dark)
        XCTAssertEqual(vLightA, vScrollA)
        XCTAssertEqual(vLightB, vScrollB)
        XCTAssertNotEqual(vLightA, vLightB)
    }
}
