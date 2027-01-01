import AppKit

/// Synthetic chat pane shared with the isolated HTTP integration probe.
func renderChatFixture(_ rows: [String], header: String?, selected: String = "Studio",
                       offset: Int = 0, hide: Int? = nil, dark: Bool = false,
                       recall: Bool = false, labels: [Int: String] = [:],
                       alternate: Int? = nil) throws -> CGImage {
    let w = 2000, h = 1600, left = 560
    guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.coderInvalidValue) }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
    func fill(_ x: Int, _ top: Int, _ width: Int, _ height: Int, _ color: NSColor) {
        cg.setFillColor(color.cgColor)
        cg.fill(CGRect(x: x, y: h - top - height, width: width, height: height))
    }
    func label(_ text: String, _ x: Int, _ top: Int, _ size: CGFloat, _ color: NSColor) {
        (text as NSString).draw(at: NSPoint(x: x, y: h - top - Int(size * 1.2)), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium), .foregroundColor: color])
    }
    let canvas = NSColor(white: dark ? 0.115 : 0.94, alpha: 1)
    let fg = dark ? NSColor.white : NSColor.black
    fill(0, 0, w, h, canvas)
    fill(0, 0, left, h, .darkGray)
    fill(120, 340, 440, 160, NSColor(red: 0.06, green: 0.65, blue: 0.43, alpha: 1))
    fill(144, 370, 100, 100, .blue)
    fill(150, 392, 40, 62, .yellow)
    label(selected, 264, 360, 30, .white)
    fill(left, 128, w - left, 2, .gray)
    fill(left, 1280, w - left, 2, .gray)
    if let header { label(header + " (24)", left + 40, 40, 36, fg) }
    for (i, text) in rows.enumerated() {
        let y = 220 + i * 216 + offset
        fill(left + 40, y, 100, 100, alternate == i ? .purple : .blue)
        fill(left + 45, y + 13, 28, 66, .systemTeal)
        fill(left + 60, y + 50, 45, 26, .orange)
        fill(left + 96, y + 6, 22, 38, .yellow)
        if hide != i { label(labels[i] ?? "Quartz", left + 166, y + 6, 32, .gray) }
        fill(left + 165, y + 66, 548, 90, dark ? NSColor(white: 0.20, alpha: 1) : .white)
        label(text, left + 189, y + 90, 36, fg)
    }
    if recall { label("You recalled a message", 1080, 970, 34, .gray) }
    guard let image = cg.makeImage() else { throw CocoaError(.coderInvalidValue) }
    return image
}
