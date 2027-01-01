import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    /// Called only for a label already associated with a peer bubble. A local Vision read
    /// gets the full strokes of tiny gray characters that can disappear at window scale.
    func checkSenderLabel(_ item: ObsItem, in crop: RGBABuffer, budget: inout Int) -> String? {
        let original = item.text
        let weak = item.confidence < 0.5
        // Short, faint labels are easy to mistake for an avatar. Longer labels have
        // already passed the geometry and canvas checks, including separate role badges.
        let fallback = weak && original.count <= 3 ? nil : original
        guard budget > 0, crop.area.width > 0, crop.area.height > 0,
              !isPaused(), !Task.isCancelled else { return fallback }

        // The observation is in full-window Vision coordinates, the image is the body
        // crop with its origin at the top left. Never extend into the header or composer.
        let w = CGFloat(crop.width) / crop.area.width
        let h = CGFloat(crop.height) / crop.area.height
        let box = CGRect(x: (item.x - crop.area.minX) * w, y: (crop.area.maxY - item.y - item.h) * h,
                         width: item.w * w, height: item.h * h)
        func simpleName(_ s: String) -> Bool {
            (1...12).contains(s.count) && s != "群主" && s != "管理员" && s != "我"
                && s.unicodeScalars.allSatisfy { $0.properties.isIdeographic }
        }
        guard (weak || box.height <= 20), box.height <= 48, box.width <= 360,
              simpleName(original) else { return fallback }

        func read(pad: CGFloat) -> String? {
            let rect = box.insetBy(dx: -pad, dy: -pad / 2).integral
            guard budget > 0, !isPaused(), !Task.isCancelled,
                  CGRect(x: 0, y: 0, width: crop.width, height: crop.height).contains(rect),
                  let clip = crop.image.cropping(to: rect) else { return nil }
            budget -= 1
            guard let lines = try? runVisionOCR(on: clip, probeGreen: false), lines.count == 1,
                  let focused = lines[0].cleaned(), focused.confidence >= 0.8,
                  simpleName(focused.text), focused.text.count == original.count,
                  abs(focused.x + focused.w / 2 - 0.5) * rect.width <= pad,
                  abs(focused.y + focused.h / 2 - 0.5) * rect.height <= pad / 2 else { return nil }
            return focused.text
        }

        guard let first = read(pad: 12) else { return fallback }
        if first == original { return original }
        // A change requires two agreeing isolated reads. A conflicting label can
        // never replace the body or make the speaker the device owner.
        guard first == read(pad: 20) else { return nil }
        return first
    }
}
