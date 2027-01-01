import Foundation

extension NativeWeChatOCRSensor {
    /// Vision can omit an ellipsis, leaving a plausible but different chat name.
    /// Look for three small aligned ink runs next to title text in the 2x header.
    /// A distant menu icon and the window controls have no adjacent title on the left.
    static func hasTitleEllipsis(gray: [UInt8], ink: [Bool], background: UInt8) -> Bool {
        let width = ink.count
        guard width > 0 else { return false }
        let height = gray.count / width
        guard height > 4 else { return false }
        var dots: [CGRect] = []
        var lastTextEnd: Int?
        var x = 0
        while x < width {
            guard ink[x] else { x += 1; continue }
            let start = x
            while x < width && ink[x] { x += 1 }
            let size = x - start
            var top = height, bottom = 0
            for col in start..<x {
                for row in 2..<(height - 2) where abs(Int(gray[row * width + col]) - Int(background)) >= 24 {
                    top = min(top, row)
                    bottom = max(bottom, row)
                }
                if bottom - top >= 10 { break }
            }
            let h = bottom - top + 1
            if h > 10 {
                lastTextEnd = x
                dots.removeAll(keepingCapacity: true)
                continue
            }
            guard let end = lastTextEnd, start - end < 105,
                  (2...10).contains(size), (2...10).contains(h), abs(size - h) <= 3 else {
                dots.removeAll(keepingCapacity: true)
                continue
            }
            let dot = CGRect(x: start, y: top, width: size, height: h)
            if let prior = dots.last,
               abs(dot.midY - prior.midY) > 2 || abs(dot.width - prior.width) > 2 || dot.minX - prior.maxX > 13 {
                dots.removeAll(keepingCapacity: true)
            }
            dots.append(dot)
            if dots.count == 3 {
                if abs((dots[2].midX - dots[1].midX) - (dots[1].midX - dots[0].midX)) <= 3 { return true }
                dots.removeFirst()
            }
        }
        return false
    }
}
