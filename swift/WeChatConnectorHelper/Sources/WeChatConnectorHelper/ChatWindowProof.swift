import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// No window ID, timing hint or last-seen name can establish a room on its own.
/// This secondary witness is used solely for equality, never for title lookup.
struct ChatWindowProof: Equatable {
    let window: UInt32
    let width: Int
    let height: Int
    let pane: Int
    let floor: Int
    let caption: String?
    let selected: SHA256.Digest?

    init(_ image: CGImage, window: UInt32, paneLeft: Double, inputFloor: Double, nativeTitle: String?) {
        self.window = window
        width = image.width
        height = image.height
        pane = Int((paneLeft * Double(width)).rounded())
        floor = Int((inputFloor * Double(height)).rounded())
        caption = nativeTitle.map { ChatAmbientPolicy.displayTitle(WeChatText.sanitize($0, as: .title)) }
        selected = Self.selectedRoom(in: image, pane: pane)
    }

    var canBridge: Bool { selected != nil || caption?.isEmpty == false }

    /// The app requests 2x captures. Locate a single full selected row by the
    /// green margins. Include the complete top line. Reserving a fixed
    /// timestamp width can drop real title suffixes. A changed timestamp
    /// may veto recovery. Never OCR the sidebar or read the preview line.
    private static func selectedRoom(in image: CGImage, pane: Int) -> SHA256.Digest? {
        let h = image.height
        guard (380...1600).contains(pane), (400...8192).contains(h), pane <= image.width else { return nil }
        func strip(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> NativeWeChatOCRSensor.RGBABuffer? {
            guard let tile = image.cropping(to: CGRect(x: x, y: y, width: width, height: height)),
                  tile.width == width, tile.height == height else { return nil }
            return .init(cgImage: tile)
        }
        guard let left = strip(129, 0, 1, h), let right = strip(pane - 18, 0, 1, h) else { return nil }
        func green(_ bytes: [UInt8], _ row: Int) -> Bool {
            let i = row * 4, r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
            return g >= 100 && g - r >= 65 && g - b >= 24 && b - r >= 25
        }
        var start = 0
        var found: Range<Int>?
        for y in 0...h {
            if y != h && green(left.bytes, y) && green(right.bytes, y) { continue }
            if y - start >= 100 {
                guard found == nil, start >= 80, y < h, y - start <= 220 else { return nil }
                found = start..<y
            }
            start = y + 1
        }
        guard let row = found,
              let band = strip(144, row.lowerBound + 18, pane - 144 - 18, min(57, row.count / 2)) else { return nil }
        var labelInk = 0
        for y in 0..<band.height {
            for x in 114..<band.width {
                let i = (band.width * y + x) * 4
                if band.bytes[i] > 160 && band.bytes[i+1] > 180 && band.bytes[i+2] > 155 { labelInk += 1 }
            }
        }
        guard labelInk >= 50 else { return nil }
        // Two sidebar rows can have indistinguishable truncated captions.
        // Never bridge a change of selection position on those pixels alone.
        var hash = SHA256()
        withUnsafeBytes(of: row.lowerBound) { hash.update(bufferPointer: $0) }
        band.bytes.withUnsafeBytes { hash.update(bufferPointer: $0) }
        return hash.finalize()
    }
}

/// Detect intervening actions even if the owner pauses and resumes between
/// ticks. Only stat the control files. Do not open the archive or any chat.
struct ChatControlStamp: Equatable {
    private var values: [Int64] = []
    private var archiveActions: [Int64] = []
    // A repeated phrase can change ordinal as labels change. Only deletion
    // and visibility edits have to cross that ordinal boundary.
    var archiveDigest: String {
        EngineManager.sha256Prefix(archiveActions.map(String.init).joined(separator: ","), length: 16)
    }
    var digest: String {
        EngineManager.sha256Prefix(values.map(String.init).joined(separator: ","), length: 16)
    }

    init?(in root: URL, additional: [String] = [], directories: [String] = []) {
        for name in directories {
            var info = stat()
            guard lstat(root.appendingPathComponent(name).path, &info) == 0 else {
                guard errno == ENOENT else { return nil }
                values.append(0)
                continue
            }
            // A normal append changes directory timestamps, but a replacement
            // or a change in access mode requires a new review.
            values += [2, Int64(info.st_dev), Int64(bitPattern: info.st_ino),
                       Int64(info.st_mode), Int64(info.st_uid)]
        }
        for file in ["privacy_pause.json", "privacy_pause_history.json", "raw/_tombstones.jsonl",
                     "raw/_privacy_overrides.jsonl", "plugin_configs/rawmemory-connector-wechat.json",
                     "inbox/chat/chat_allowlist.json"] + additional {
            let start = values.count
            defer {
                if file.hasPrefix("raw/") { archiveActions.append(contentsOf: values[start...]) }
            }
            var info = stat()
            guard lstat(root.appendingPathComponent(file).path, &info) == 0 else {
                guard errno == ENOENT else { return nil }
                values.append(0)
                continue
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { return nil }
            values += [1, Int64(bitPattern: info.st_ino), info.st_size, Int64(info.st_ctimespec.tv_sec),
                       Int64(info.st_ctimespec.tv_nsec)]
        }
    }
}
