import AppKit
import XCTest
@testable import WeChatConnectorHelper

final class SenderLabelCheckTests: XCTestCase {
    private typealias Item = NativeWeChatOCRSensor.ObsItem
    private let engine = EngineManager(dataDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
                                       baseURL: URL(string: "http://localhost")!)
    private lazy var sensor = NativeWeChatOCRSensor(engine: engine, isPaused: { false }, onCaptureSummary: { _, _ in })

    /// Draw a label at a known position in a synthetic body crop, far from canvas edges.
    private func sample(_ name: String = "白色花房") throws -> NativeWeChatOCRSensor.RGBABuffer {
        let c = try XCTUnwrap(CGContext(data: nil, width: 600, height: 300, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        c.setFillColor(gray: 0.95, alpha: 1)
        c.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        (name as NSString).draw(at: CGPoint(x: 102, y: 98), withAttributes: [
            .font: NSFont.systemFont(ofSize: 18), .foregroundColor: NSColor(calibratedWhite: 0.66, alpha: 1)
        ])
        let image = try XCTUnwrap(c.makeImage())
        return try XCTUnwrap(.init(cgImage: image, area: CGRect(x: 0.25, y: 0.2, width: 0.75, height: 0.6)))
    }

    private func item(_ name: String, _ confidence: Float = 1) -> Item {
        Item(text: name, x: 0.38, y: 0.4, w: 0.0875, h: 0.038, confidence: confidence, isGreen: false)
    }

    func testRealVisionCanCorrectAClippedFirstStrokeInAConfirmedNickname() throws {
        var budget = 6
        let pixels = try sample()
        let label = sensor.checkSenderLabel(item("百色花房"), in: pixels, budget: &budget)
        XCTAssertEqual(label, "白色花房")
        XCTAssertEqual(budget, 4)
        XCTAssertEqual(sensor.checkSenderLabel(item("白色花房", 0.3), in: pixels, budget: &budget), "白色花房")
        XCTAssertEqual(budget, 3)
    }

    func testNoRecoveryWithoutIndependentPixelSupport() throws {
        let pixels = try sample("")
        var budget = 6
        XCTAssertNil(sensor.checkSenderLabel(item("花房", 0.3), in: pixels, budget: &budget))
        XCTAssertEqual(sensor.checkSenderLabel(item("正常标签"), in: pixels, budget: &budget), "正常标签")
        var shifted = item("花房", 0.3)
        shifted.x = 0.25
        XCTAssertNil(sensor.checkSenderLabel(shifted, in: pixels, budget: &budget))
        let paused = NativeWeChatOCRSensor(engine: engine, isPaused: { true }, onCaptureSummary: { _, _ in })
        let old = budget
        XCTAssertNil(paused.checkSenderLabel(item("花房", 0.3), in: pixels, budget: &budget))
        XCTAssertEqual(old, budget)
    }

    func testNoCorrectionsToOrdinaryTextRolesOrUnrelatedNames() throws {
        let pixels = try sample()
        var budget = 6
        var large = item("正常字号")
        large.h = 0.065
        for label in [large, item("管理员 松树"), item("self"), item("A1"), item("引号：内容"), item("群主")] {
            XCTAssertEqual(sensor.checkSenderLabel(label, in: pixels, budget: &budget), label.text)
        }
        XCTAssertEqual(budget, 6)
        XCTAssertNil(sensor.checkSenderLabel(item("无关", 0.3), in: pixels, budget: &budget))
        budget = 0
        XCTAssertNil(sensor.checkSenderLabel(item("无关", 0.3), in: pixels, budget: &budget))
        XCTAssertEqual(sensor.checkSenderLabel(item("正常标签"), in: pixels, budget: &budget), "正常标签")
        XCTAssertEqual(budget, 0)
    }
}
