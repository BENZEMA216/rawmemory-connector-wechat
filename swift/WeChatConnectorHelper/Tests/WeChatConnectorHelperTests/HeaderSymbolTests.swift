import AppKit
import XCTest
@testable import WeChatConnectorHelper

final class HeaderSymbolTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor

    // Render only one synthetic glyph. In a second suite whole windows exercise
    // the production ink mask, Vision, and session routing together.
    private func unaccounted(_ glyph: String, size: Int, dark: Bool) throws -> Bool {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 102, height: 95, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(gray: dark ? 0.10 : 0.96, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 102, height: 95))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (glyph as NSString).draw(at: NSPoint(x: 14, y: 18), withAttributes: [
            .font: NSFont.systemFont(ofSize: CGFloat(size)), .foregroundColor: dark ? NSColor.white : NSColor.black
        ])
        let image = try XCTUnwrap(context.makeImage())
        let pixels = try XCTUnwrap(Sensor.RGBABuffer(cgImage: image))
        let bg = try XCTUnwrap(pixels.canvasLuma)
        var ink = Array(repeating: false, count: pixels.width)
        for x in 0..<pixels.width {
            for y in 2..<(pixels.height - 2) {
                let i = 4 * (y * pixels.width + x)
                let luma = (Int(pixels.bytes[i]) + Int(pixels.bytes[i + 1]) + Int(pixels.bytes[i + 2])) / 3
                if abs(luma - bg) >= 14 { ink[x] = true; break }
            }
        }
        return Sensor.hasUnresolvedHeaderSymbol(image, ink: ink)
    }

    func testSystemControlsAndNormalTextStayUsable() throws {
        for text in ["🔔", "🔕", "📌", "黑", "家", "影", "東", "A", "T", "旗", "曦", "%", "福", "群", "冕"] {
            for size in [24, 28, 32, 36, 40] {
                for dark in [false, true] {
                    XCTAssertFalse(try unaccounted(text, size: size, dark: dark), "\(text) \(size) dark=\(dark)")
                }
            }
        }
    }

    func testUnrecognizedPictographsCannotBecomeControls() throws {
        let symbols = "💛💥🙋🔒🔥🍋📍🍺⭐🌟🚀🇨🇳🎨🪴🤗💡⚡🟡🧡🌞❤️🧢💬🎉💚🙏😇😕⚠️⚽✋🌸🐟🌈🍁🎸😀👑♻️🎄👩‍💻✈️"
        for glyph in symbols {
            for size in [24, 28, 32, 36, 40] {
                for dark in [false, true] {
                    XCTAssertTrue(try unaccounted(String(glyph), size: size, dark: dark), "\(glyph) \(size) dark=\(dark)")
                }
            }
        }
    }
}
