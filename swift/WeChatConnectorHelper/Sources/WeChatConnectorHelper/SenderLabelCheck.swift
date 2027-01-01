import CoreGraphics
import Foundation

extension NativeWeChatOCRSensor {
    /// Read only the nickname band to the right of the avatar, above the
    /// peer bubble. A failed read is an unknown speaker, never body text.
    func readBesideAvatar(_ box: CGRect, _ sample: AvatarSample, _ body: RGBABuffer, _ budget: inout Int) -> ObsItem? {
        let tile = sample.bounds, area = body.area
        let left = tile.maxX + tile.width * 0.02
        let bottom = max(sample.line.maxY + 0.10 * tile.height, tile.minY + 0.31 * tile.height)
        let top = min(area.maxY, tile.maxY + tile.height * 0.07)
        let right = min(area.maxX, box.maxX + 0.5 * tile.width)
        guard box.maxX > left + tile.width * 0.10, box.midY > bottom, top > bottom,
              budget > 0, !isPaused(), !Task.isCancelled else { return nil }
        budget -= 1
        let region = CGRect(x: (left - area.minX) / area.width, y: (bottom - area.minY) / area.height,
                            width: (right - left) / area.width, height: (top - bottom) / area.height)
        guard let labels = try? runVisionOCR(on: body.image, probeGreen: false, region: region),
              labels.count == 1, var label = labels[0].cleaned(), label.confidence >= 0.5 else { return nil }
        label.x = area.minX + label.x * area.width
        label.y = area.minY + label.y * area.height
        label.w *= area.width
        label.h *= area.height
        let page = CGRect(x: label.x, y: label.y, width: label.w, height: label.h)
        guard page.maxX < right - 0.03 * tile.width, page.minX > left, page.intersects(box),
              Self.classifyLineSurface(box: page, isGreen: false, rgba: body) == .canvas else { return nil }
        label.labelOnly = true
        return label
    }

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
                && s.unicodeScalars.allSatisfy {
                    $0.properties.isIdeographic
                        || (weak && original.count <= 3 && $0.isASCII && CharacterSet.alphanumerics.contains($0))
                }
        }
        guard (weak || box.height <= 20), box.height <= 48, box.width <= 360,
              simpleName(original) else { return fallback }

        func read(pad: CGFloat, magnify: Bool = false) -> ObsItem? {
            let rect = box.insetBy(dx: -pad, dy: -pad / 2).integral
            guard budget > 0, !isPaused(), !Task.isCancelled,
                  CGRect(x: 0, y: 0, width: crop.width, height: crop.height).contains(rect),
                  let clip = crop.image.cropping(to: rect),
                  let input = magnify ? upscaleAndPadTile(clip, bgGray: 0, padX: 0, padY: 0) : clip else { return nil }
            budget -= 1
            guard let lines = try? runVisionOCR(on: input, probeGreen: false), lines.count == 1,
                  let focused = lines[0].cleaned(), focused.confidence >= 0.5,
                  simpleName(focused.text), focused.text.count == original.count,
                  abs(focused.x + focused.w / 2 - 0.5) * rect.width <= pad,
                  abs(focused.y + focused.h / 2 - 0.5) * rect.height <= pad / 2 else { return nil }
            return focused
        }

        guard let first = read(pad: 12) else { return fallback }
        if first.confidence < 0.8 {
            // A faint, short CJK name can remain uncertain even in the
            // isolated crop. A magnified read may confirm the same spelling
            // only. Stop at a conflict and share the per-frame retry budget.
            if weak, original.count <= 3, first.text == original,
               original.unicodeScalars.allSatisfy({ $0.properties.isIdeographic }) {
                for pad: CGFloat in [8, 16] {
                    guard let larger = read(pad: pad, magnify: true) else { continue }
                    guard larger.text == original else { return nil }
                    if larger.confidence >= 0.8 { return original }
                }
                return nil
            }
            // Tiny mixed-script labels may look Latin at window scale. Require
            // the same complete label at 2x and a high-confidence confirmation.
            guard weak, original.count <= 3,
                  first.text.unicodeScalars.contains(where: { $0.properties.isIdeographic }),
                  first.text.unicodeScalars.contains(where: { $0.isASCII }),
                  let second = read(pad: 6, magnify: true), second.confidence >= 0.8,
                  second.text == first.text else { return fallback }
            return second.text
        }
        if first.text == original { return original }
        // A change requires two agreeing isolated reads. A conflicting label can
        // never replace the body or make the speaker the device owner.
        guard let second = read(pad: 20), second.confidence >= 0.8, first.text == second.text else { return nil }
        return first.text
    }
}
