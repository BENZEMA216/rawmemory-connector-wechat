import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import WeChatConnectorHelper

/// Synthetic isolated fixtures for local-only SenderLinks persistent sidecar.
/// No real user data, no live app, no network.
final class SenderLinksTests: XCTestCase {
    private typealias Sensor = NativeWeChatOCRSensor
    private typealias RGB = (r: CGFloat, g: CGFloat, b: CGFloat)

    private static let baseNow: Int64 = 1_800_000_000_000 // 2027-01-15T08:00:00Z
    private static let dayMs: Int64 = 86_400_000

    private static let avatarAlpha: Sensor.PeerAvatar = makeSyntheticAvatar(
        tl: (42 / 255, 118 / 255, 210 / 255),
        tr: (235 / 255, 185 / 255, 58 / 255),
        bl: (52 / 255, 168 / 255, 96 / 255),
        br: (214 / 255, 78 / 255, 72 / 255)
    )
    private static let avatarBeta: Sensor.PeerAvatar = makeSyntheticAvatar(
        tl: (132 / 255, 62 / 255, 168 / 255),
        tr: (64 / 255, 192 / 255, 184 / 255),
        bl: (242 / 255, 128 / 255, 64 / 255),
        br: (44 / 255, 76 / 255, 138 / 255)
    )
    private static let avatarGamma: Sensor.PeerAvatar = makeSyntheticAvatar(
        tl: (220 / 255, 68 / 255, 128 / 255),
        tr: (40 / 255, 152 / 255, 112 / 255),
        bl: (246 / 255, 206 / 255, 70 / 255),
        br: (60 / 255, 92 / 255, 188 / 255)
    )

    private static func makeSyntheticAvatar(tl: RGB, tr: RGB, bl: RGB, br: RGB) -> Sensor.PeerAvatar {
        let width = 480, height = 320, sidebar = 100
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let w = CGFloat(width), h = CGFloat(height)
        ctx.setFillColor(red: 243 / 255, green: 243 / 255, blue: 243 / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(red: 247 / 255, green: 247 / 255, blue: 247 / 255, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(sidebar), height: h))
        ctx.setFillColor(red: 229 / 255, green: 229 / 255, blue: 229 / 255, alpha: 1)
        ctx.fill(CGRect(x: CGFloat(sidebar - 1), y: 0, width: 2, height: h))

        // Peer bubble
        let bubbleRect = CGRect(x: CGFloat(sidebar + 76), y: h - 104 - 48, width: 220, height: 48)
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(bubbleRect)

        // 48x48 quadrant avatar tile in gutter
        let tileRect = CGRect(x: CGFloat(sidebar + 16), y: h - 100 - 48, width: 48, height: 48)
        let hw = tileRect.width / 2, hh = tileRect.height / 2
        func fill(_ c: RGB, _ r: CGRect) {
            ctx.setFillColor(red: c.r, green: c.g, blue: c.b, alpha: 1)
            ctx.fill(r)
        }
        fill(bl, CGRect(x: tileRect.minX, y: tileRect.minY, width: hw, height: hh))
        fill(br, CGRect(x: tileRect.minX + hw, y: tileRect.minY, width: hw, height: hh))
        fill(tl, CGRect(x: tileRect.minX, y: tileRect.minY + hh, width: hw, height: hh))
        fill(tr, CGRect(x: tileRect.minX + hw, y: tileRect.minY + hh, width: hw, height: hh))

        let img = ctx.makeImage()!
        let buf = Sensor.RGBABuffer(cgImage: img)!
        let paneLeft = Double(sidebar) / Double(width)
        let firstLine = CGRect(
            x: 188.0 / Double(width),
            y: (Double(height) - 114.0 - 24.0) / Double(height),
            width: 160.0 / Double(width),
            height: 24.0 / Double(height)
        )
        return Sensor.peerAvatar(in: buf, paneLeft: paneLeft, firstLine: firstLine)!
    }

    private func makeTempRoot(_ name: String = "wx-sender-links") throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(root.path, mode_t(0o700)), 0)
        addTeardownBlock {
            _ = Darwin.chmod(root.path, mode_t(0o700))
            if let entries = try? FileManager.default.subpathsOfDirectory(atPath: root.path) {
                for rel in entries {
                    let full = root.appendingPathComponent(rel).path
                    var st = stat()
                    if Darwin.lstat(full, &st) == 0, (st.st_mode & S_IFMT) != S_IFLNK {
                        _ = Darwin.chmod(full, (st.st_mode & S_IFMT) == S_IFDIR ? mode_t(0o700) : mode_t(0o600))
                    }
                }
            }
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func makeSource(room: String, index: Int) -> String {
        let hex20 = String(format: "%020llx", UInt64(index))
        return "wechat:\(room):ocr:\(hex20)"
    }

    private func writePrivateFile(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        XCTAssertEqual(Darwin.chmod(url.path, mode), 0)
    }

    private func posixStat(_ path: String) throws -> stat {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return st
    }

    private func parseJSONObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func computeExpectedKeyHex(saltHex: String, source: String, observed: Int64) throws -> String {
        XCTAssertEqual(saltHex.count, 64)
        var saltBytes = Data(capacity: 32)
        var idx = saltHex.startIndex
        while idx < saltHex.endIndex {
            let next = saltHex.index(idx, offsetBy: 2)
            let byte = try XCTUnwrap(UInt8(saltHex[idx..<next], radix: 16))
            saltBytes.append(byte)
            idx = next
        }
        let payload = Data("receipt\u{001F}\(source)\u{001F}\(observed)".utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: payload, using: SymmetricKey(data: saltBytes))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    private func isLowerHex(_ s: String, count: Int) -> Bool {
        s.utf8.count == count && s.utf8.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x61 && $0 <= 0x66) }
    }

    // MARK: - 1. Independent Python Key Vectors & Exact Compact JSON Format

    func testIndependentPythonKeyVectorsAndExactCompactJSONFormat() throws {
        // Known vectors independently computed in Python:
        //   hmac.new(bytes.fromhex(salt_hex), ("receipt\x1f" + source + "\x1f" + str(observed)).encode("utf-8"), hashlib.sha256).hexdigest()
        let vectors: [(salt: String, room: String, source: String, observed: Int64, expectedKey: String)] = [
            (
                salt: "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
                room: "wx_amb_0123456789ab",
                source: "wechat:wx_amb_0123456789ab:ocr:abcdef0123456789abcd",
                observed: 1_767_225_600_123,
                expectedKey: "a6592130c91413e9ffed3e360edcfd6ee41ef24cf82806cbc56208e4fbebfebe"
            ),
            (
                salt: "f0e1d2c3b4a5968778695a4b3c2d1e0f0123456789abcdefdeadbeefcafebabe",
                room: "12345678@chatroom",
                source: "wechat:12345678@chatroom:ocr:0123456789abcdef0123",
                observed: 1_800_000_000_000,
                expectedKey: "d418ca9e7ce2c5856f2002f80047bdec572e75ab2123766e1328ddd3bb1ebf15"
            ),
        ]

        let root = try makeTempRoot("wx-vectors")
        for (idx, vec) in vectors.enumerated() {
            let dir = root.appendingPathComponent("vec-\(idx)")
            let file = dir.appendingPathComponent(SenderLinks.fileName)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            XCTAssertEqual(Darwin.chmod(dir.path, mode_t(0o700)), 0)
            try writePrivateFile(Data("{\"version\":1,\"salt\":\"\(vec.salt)\",\"rows\":[]}".utf8), to: file)

            let links = SenderLinks(stateDir: dir)
            let item = SenderLinks.Item(room: vec.room, source: vec.source, observed: vec.observed, avatar: Self.avatarAlpha)
            XCTAssertTrue(links.record([item], now: vec.observed, while: { true }))

            let raw = try String(contentsOf: file, encoding: .utf8)
            let obj = try parseJSONObject(Data(raw.utf8))
            XCTAssertEqual(obj["version"] as? Int, 1)
            XCTAssertEqual(obj["salt"] as? String, vec.salt)
            let rows = try XCTUnwrap(obj["rows"] as? [[String: Any]])
            XCTAssertEqual(rows.count, 1)
            let row = try XCTUnwrap(rows.first)
            let key = try XCTUnwrap(row["key"] as? String)
            let avatar = try XCTUnwrap(row["avatar"] as? String)
            let at = try XCTUnwrap(row["at"] as? Int64)
            XCTAssertEqual(key, vec.expectedKey)
            XCTAssertTrue(isLowerHex(avatar, count: 64))
            XCTAssertNotEqual(avatar, SenderLinks.ambiguousAvatar)
            XCTAssertEqual(at, vec.observed)

            // Exact compact JSON structure and key order with zero whitespace.
            let expectedJSON = "{\"version\":1,\"salt\":\"\(vec.salt)\",\"rows\":[{\"key\":\"\(vec.expectedKey)\",\"avatar\":\"\(avatar)\",\"at\":\(vec.observed)}]}"
            XCTAssertEqual(raw, expectedJSON)

            // No plaintext identifiers, rooms, source IDs, or names leak to disk.
            for forbidden in [vec.room, vec.source, "wechat", "ocr", "receipt", "PeerAvatar", "chatroom", "abcdef0123456789abcd"] {
                XCTAssertFalse(raw.contains(forbidden), "unexpected plaintext leak: \(forbidden)")
            }
        }
    }

    // MARK: - 2. Unique Salt Per Store & Cross-Room Unlinkability

    func testFreshStoreUniqueSaltAndCrossRoomCrossStoreAvatarUnlinkability() throws {
        let root = try makeTempRoot("wx-unlink")
        let dirA = root.appendingPathComponent("store-a")
        let dirB = root.appendingPathComponent("store-b")
        let now = Self.baseNow

        let room1 = "wx_amb_111111111111"
        let room2 = "wx_amb_222222222222"
        let src1a = makeSource(room: room1, index: 1)
        let src1b = makeSource(room: room1, index: 2)
        let src1c = makeSource(room: room1, index: 3)
        let src2a = makeSource(room: room2, index: 1)

        XCTAssertTrue(SenderLinks(stateDir: dirA).record([
            SenderLinks.Item(room: room1, source: src1a, observed: now - 300, avatar: Self.avatarAlpha),
            SenderLinks.Item(room: room1, source: src1b, observed: now - 200, avatar: Self.avatarAlpha),
            SenderLinks.Item(room: room1, source: src1c, observed: now - 100, avatar: Self.avatarBeta),
            SenderLinks.Item(room: room2, source: src2a, observed: now - 50, avatar: Self.avatarAlpha),
        ], now: now, while: { true }))

        XCTAssertTrue(SenderLinks(stateDir: dirB).record([
            SenderLinks.Item(room: room1, source: src1a, observed: now - 300, avatar: Self.avatarAlpha),
        ], now: now, while: { true }))

        let dataA = try Data(contentsOf: dirA.appendingPathComponent(SenderLinks.fileName))
        let dataB = try Data(contentsOf: dirB.appendingPathComponent(SenderLinks.fileName))
        let objA = try parseJSONObject(dataA)
        let objB = try parseJSONObject(dataB)

        let saltA = try XCTUnwrap(objA["salt"] as? String)
        let saltB = try XCTUnwrap(objB["salt"] as? String)
        XCTAssertTrue(isLowerHex(saltA, count: 64))
        XCTAssertTrue(isLowerHex(saltB, count: 64))
        XCTAssertNotEqual(saltA, saltB, "each local store must generate a unique random salt")

        let rowsA = try XCTUnwrap(objA["rows"] as? [[String: Any]])
        let rowsB = try XCTUnwrap(objB["rows"] as? [[String: Any]])
        var byKeyA: [String: String] = [:]
        for r in rowsA {
            byKeyA[try XCTUnwrap(r["key"] as? String)] = try XCTUnwrap(r["avatar"] as? String)
        }

        let k1a = try computeExpectedKeyHex(saltHex: saltA, source: src1a, observed: now - 300)
        let k1b = try computeExpectedKeyHex(saltHex: saltA, source: src1b, observed: now - 200)
        let k1c = try computeExpectedKeyHex(saltHex: saltA, source: src1c, observed: now - 100)
        let k2a = try computeExpectedKeyHex(saltHex: saltA, source: src2a, observed: now - 50)

        let av1a = try XCTUnwrap(byKeyA[k1a])
        let av1b = try XCTUnwrap(byKeyA[k1b])
        let av1c = try XCTUnwrap(byKeyA[k1c])
        let av2a = try XCTUnwrap(byKeyA[k2a])

        // Same avatar in same room -> identical token.
        XCTAssertEqual(av1a, av1b)
        // Different avatar in same room -> different token.
        XCTAssertNotEqual(av1a, av1c)
        // Same avatar in different room -> unlinkable token.
        XCTAssertNotEqual(av1a, av2a)

        // Same item in store B -> different key and different avatar token (cross-store unlinkable).
        let kB = try XCTUnwrap(rowsB.first?["key"] as? String)
        let avB = try XCTUnwrap(rowsB.first?["avatar"] as? String)
        XCTAssertEqual(kB, try computeExpectedKeyHex(saltHex: saltB, source: src1a, observed: now - 300))
        XCTAssertNotEqual(kB, k1a)
        XCTAssertNotEqual(avB, av1a)

        // PeerAvatar stays opaque and validates keyedToken arguments.
        XCTAssertEqual(String(describing: Self.avatarAlpha), "PeerAvatar")
        XCTAssertEqual(String(reflecting: Self.avatarAlpha), "PeerAvatar")
        XCTAssertNil(Self.avatarAlpha.keyedToken(salt: Data(repeating: 1, count: 31), room: room1))
        XCTAssertNil(Self.avatarAlpha.keyedToken(salt: Data(repeating: 1, count: 32), room: ""))
    }

    // MARK: - 3. Exact Duplicates Stable & Conflicts Permanently Ambiguous

    func testExactDuplicatesStableAndConflictingAvatarMarksPermanentAmbiguous() throws {
        let root = try makeTempRoot("wx-conflict")
        let dir = root.appendingPathComponent("state")
        let file = dir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: dir)
        let now = Self.baseNow
        let room = "wx_amb_aaaaaaaaaaaa"
        let src1 = makeSource(room: room, index: 10)
        let src2 = makeSource(room: room, index: 20)
        let src3 = makeSource(room: room, index: 30)

        let item1A = SenderLinks.Item(room: room, source: src1, observed: now - 1000, avatar: Self.avatarAlpha)
        let item1B = SenderLinks.Item(room: room, source: src1, observed: now - 1000, avatar: Self.avatarBeta)
        let item1C = SenderLinks.Item(room: room, source: src1, observed: now - 1000, avatar: Self.avatarGamma)

        // Initial write + exact duplicate inside same batch -> stable, non-ambiguous.
        XCTAssertTrue(links.record([item1A, item1A], now: now, while: { true }))
        let firstBytes = try Data(contentsOf: file)
        let firstObj = try parseJSONObject(firstBytes)
        let salt = try XCTUnwrap(firstObj["salt"] as? String)
        let k1 = try computeExpectedKeyHex(saltHex: salt, source: src1, observed: now - 1000)
        let rows1 = try XCTUnwrap(firstObj["rows"] as? [[String: Any]])
        XCTAssertEqual(rows1.count, 1)
        let originalAvatar = try XCTUnwrap(rows1.first?["avatar"] as? String)
        XCTAssertNotEqual(originalAvatar, SenderLinks.ambiguousAvatar)

        // Re-recording exact duplicate in a subsequent call stays byte-for-byte stable.
        XCTAssertTrue(links.record([item1A], now: now + 500, while: { true }))
        XCTAssertEqual(try Data(contentsOf: file), firstBytes)

        // Conflicting avatar for same key -> permanently marked all-zero ambiguous (no last-write-wins).
        XCTAssertTrue(links.record([item1B], now: now + 1000, while: { true }))
        let conflictBytes = try Data(contentsOf: file)
        let conflictObj = try parseJSONObject(conflictBytes)
        XCTAssertEqual(conflictObj["salt"] as? String, salt)
        let conflictRows = try XCTUnwrap(conflictObj["rows"] as? [[String: Any]])
        XCTAssertEqual(conflictRows.count, 1)
        XCTAssertEqual(conflictRows.first?["key"] as? String, k1)
        XCTAssertEqual(conflictRows.first?["avatar"] as? String, SenderLinks.ambiguousAvatar)

        // Subsequent writes with original or new avatars MUST NOT clear permanent ambiguous.
        for followUp in [item1A, item1B, item1C] {
            XCTAssertTrue(links.record([followUp], now: now + 2000, while: { true }))
            XCTAssertEqual(try Data(contentsOf: file), conflictBytes)
        }

        // Same-batch conflict ([A, B] and [A, B, A]) immediately marks permanent ambiguous.
        let item2A = SenderLinks.Item(room: room, source: src2, observed: now - 500, avatar: Self.avatarAlpha)
        let item2B = SenderLinks.Item(room: room, source: src2, observed: now - 500, avatar: Self.avatarBeta)
        let item3A = SenderLinks.Item(room: room, source: src3, observed: now - 400, avatar: Self.avatarAlpha)
        let item3B = SenderLinks.Item(room: room, source: src3, observed: now - 400, avatar: Self.avatarBeta)
        XCTAssertTrue(links.record([item2A, item2B, item3A, item3B, item3A], now: now + 3000, while: { true }))

        let finalObj = try parseJSONObject(try Data(contentsOf: file))
        let finalRows = try XCTUnwrap(finalObj["rows"] as? [[String: Any]])
        let k2 = try computeExpectedKeyHex(saltHex: salt, source: src2, observed: now - 500)
        let k3 = try computeExpectedKeyHex(saltHex: salt, source: src3, observed: now - 400)
        let map = Dictionary(uniqueKeysWithValues: finalRows.compactMap { row -> (String, String)? in
            guard let k = row["key"] as? String, let av = row["avatar"] as? String else { return nil }
            return (k, av)
        })
        XCTAssertEqual(map[k1], SenderLinks.ambiguousAvatar)
        XCTAssertEqual(map[k2], SenderLinks.ambiguousAvatar)
        XCTAssertEqual(map[k3], SenderLinks.ambiguousAvatar)
    }

    // MARK: - 4. Source Structure, Timestamp Validation & Time Anomalies

    func testSourceStructureTimestampValidationAndTimeAnomalies() throws {
        let root = try makeTempRoot("wx-validate")
        let dir = root.appendingPathComponent("state")
        let file = dir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: dir)
        let now = Self.baseNow
        let room = "wx_amb_1234567890ab"
        let validSource = makeSource(room: room, index: 1)
        let validItem = SenderLinks.Item(room: room, source: validSource, observed: now, avatar: Self.avatarAlpha)

        // Malformed rooms & sources fail closed without creating files.
        let invalidItems: [SenderLinks.Item] = [
            .init(room: "", source: "wechat::ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: "room:colon", source: "wechat:room:colon:ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: "room space", source: "wechat:room space:ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: "room\u{001F}sep", source: "wechat:room\u{001F}sep:ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: "room\nline", source: "wechat:room\nline:ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: String(repeating: "a", count: 257), source: "wechat:\(String(repeating: "a", count: 257)):ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: room, source: "wechat:other-room:ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: room, source: "wechat:\(room):notif:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: room, source: "slack:\(room):ocr:0123456789abcdef0123", observed: now, avatar: Self.avatarAlpha),
            .init(room: room, source: "wechat:\(room):ocr:0123456789abcdef012", observed: now, avatar: Self.avatarAlpha),   // 19 hex
            .init(room: room, source: "wechat:\(room):ocr:0123456789abcdef01234", observed: now, avatar: Self.avatarAlpha), // 21 hex
            .init(room: room, source: "wechat:\(room):ocr:0123456789ABCDEF0123", observed: now, avatar: Self.avatarAlpha), // uppercase
            .init(room: room, source: "wechat:\(room):ocr:0123456789abcdef012g", observed: now, avatar: Self.avatarAlpha), // non-hex
            // Invalid timestamps: zero, negative, seconds, microseconds, Int64.max, future
            .init(room: room, source: validSource, observed: 0, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: -1, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: 1_800_000_000, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: 1_800_000_000_000_000, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: Int64.max, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: now + 1, avatar: Self.avatarAlpha),
            .init(room: room, source: validSource, observed: now + 60_000, avatar: Self.avatarAlpha),
        ]

        for bad in invalidItems {
            XCTAssertFalse(links.record([bad], now: now, while: { true }), "should reject \(bad.room) / \(bad.source) / \(bad.observed)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }

        // Invalid `now` values fail closed.
        for badNow: Int64 in [0, -1000, 1_800_000_000, 1_800_000_000_000_000, Int64.max] {
            XCTAssertFalse(links.record([validItem], now: badNow, while: { true }))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        }

        // Commit a valid row at `now`.
        XCTAssertTrue(links.record([validItem], now: now, while: { true }))
        let snapshot = try Data(contentsOf: file)

        // Mixed batch with one valid and one future item fails closed and preserves existing file.
        let futureItem = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: now + 10, avatar: Self.avatarBeta)
        XCTAssertFalse(links.record([validItem, futureItem], now: now, while: { true }))
        XCTAssertEqual(try Data(contentsOf: file), snapshot)

        // Clock jump backwards (`now` earlier than existing row's `at`) fails closed and retains file for owner.
        let earlierItem = SenderLinks.Item(room: room, source: makeSource(room: room, index: 3), observed: now - 5_000, avatar: Self.avatarBeta)
        XCTAssertFalse(links.record([earlierItem], now: now - 1, while: { true }))
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
        XCTAssertFalse(links.record([], now: now - 1, while: { true }))
        XCTAssertEqual(try Data(contentsOf: file), snapshot)

        // Once clock catches back up (`now >= max existing at`), recording resumes cleanly.
        XCTAssertTrue(links.record([earlierItem], now: now, while: { true }))
        let resumedObj = try parseJSONObject(try Data(contentsOf: file))
        XCTAssertEqual((resumedObj["rows"] as? [[String: Any]])?.count, 2)
    }

    // MARK: - 5. 30-Day Retention, 4096 Cap & Deterministic Ordering

    func testRetention30DayExpiryCap4096AndDeterministicOrdering() throws {
        let root = try makeTempRoot("wx-retention")
        let dir = root.appendingPathComponent("state")
        let file = dir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: dir)
        let room = "wx_amb_333333333333"
        let t0 = Self.baseNow

        // Record three rows at staggered times around the 30-day window.
        let exactExpiry = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: t0, avatar: Self.avatarAlpha)
        let justBeforeExpiry = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: t0 + 1, avatar: Self.avatarBeta)
        let olderExpired = SenderLinks.Item(room: room, source: makeSource(room: room, index: 3), observed: t0 - 1, avatar: Self.avatarGamma)
        XCTAssertTrue(links.record([olderExpired, exactExpiry, justBeforeExpiry], now: t0 + 1, while: { true }))

        let initialObj = try parseJSONObject(try Data(contentsOf: file))
        let salt = try XCTUnwrap(initialObj["salt"] as? String)
        XCTAssertEqual((initialObj["rows"] as? [[String: Any]])?.count, 3)

        // Advance `now` to exactly t0 + 30 days:
        // - olderExpired (age = 30d + 1ms) -> EXPIRED
        // - exactExpiry (age = 30d) -> EXPIRED ("Expire at 30 days")
        // - justBeforeExpiry (age = 30d - 1ms) -> KEPT
        let t30 = t0 + SenderLinks.retentionMs
        XCTAssertTrue(links.record([], now: t30, while: { true }))
        let after30 = try parseJSONObject(try Data(contentsOf: file))
        XCTAssertEqual(after30["salt"] as? String, salt, "pruning must preserve store salt")
        let keptRows = try XCTUnwrap(after30["rows"] as? [[String: Any]])
        XCTAssertEqual(keptRows.count, 1)
        XCTAssertEqual(keptRows.first?["key"] as? String, try computeExpectedKeyHex(saltHex: salt, source: justBeforeExpiry.source, observed: t0 + 1))

        // Cap newest 4096 with distinct timestamps.
        let capDir = root.appendingPathComponent("cap-distinct")
        let capFile = capDir.appendingPathComponent(SenderLinks.fileName)
        let capLinks = SenderLinks(stateDir: capDir)
        let total = 4105
        let batch = (0..<total).map { i in
            SenderLinks.Item(
                room: room,
                source: makeSource(room: room, index: 10_000 + i),
                observed: t0 + Int64(i),
                avatar: i.isMultiple(of: 2) ? Self.avatarAlpha : Self.avatarBeta
            )
        }
        XCTAssertTrue(capLinks.record(batch, now: t0 + Int64(total), while: { true }))
        let capData = try Data(contentsOf: capFile)
        XCTAssertLessThanOrEqual(capData.count, SenderLinks.maxFileBytes)
        let capObj = try parseJSONObject(capData)
        let capRows = try XCTUnwrap(capObj["rows"] as? [[String: Any]])
        XCTAssertEqual(capRows.count, SenderLinks.maxRows)
        // Newest timestamp first, oldest surviving is t0 + (total - 4096).
        XCTAssertEqual(capRows.first?["at"] as? Int64, t0 + Int64(total - 1))
        XCTAssertEqual(capRows.last?["at"] as? Int64, t0 + Int64(total - SenderLinks.maxRows))
        // Store at exact 4096 capacity remains readable and updatable on subsequent call.
        let newest = SenderLinks.Item(room: room, source: makeSource(room: room, index: 99_999), observed: t0 + Int64(total + 5), avatar: Self.avatarGamma)
        XCTAssertTrue(capLinks.record([newest], now: t0 + Int64(total + 5), while: { true }))
        let capObj2 = try parseJSONObject(try Data(contentsOf: capFile))
        let capRows2 = try XCTUnwrap(capObj2["rows"] as? [[String: Any]])
        XCTAssertEqual(capRows2.count, SenderLinks.maxRows)
        XCTAssertEqual(capRows2.first?["at"] as? Int64, t0 + Int64(total + 5))
        XCTAssertEqual(capRows2.last?["at"] as? Int64, t0 + Int64(total - SenderLinks.maxRows + 1))

        // Deterministic tie-breaking when > 4096 rows share the exact same `observed` ms.
        let fixedSalt = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let detDir1 = root.appendingPathComponent("det-1")
        let detDir2 = root.appendingPathComponent("det-2")
        for d in [detDir1, detDir2] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            XCTAssertEqual(Darwin.chmod(d.path, mode_t(0o700)), 0)
            try writePrivateFile(Data("{\"version\":1,\"salt\":\"\(fixedSalt)\",\"rows\":[]}".utf8), to: d.appendingPathComponent(SenderLinks.fileName))
        }
        let sameTsItems = (0..<4120).map { i in
            SenderLinks.Item(room: room, source: makeSource(room: room, index: 50_000 + i), observed: t0, avatar: Self.avatarAlpha)
        }
        XCTAssertTrue(SenderLinks(stateDir: detDir1).record(sameTsItems, now: t0, while: { true }))
        XCTAssertTrue(SenderLinks(stateDir: detDir2).record(Array(sameTsItems.reversed()), now: t0, while: { true }))
        let detBytes1 = try Data(contentsOf: detDir1.appendingPathComponent(SenderLinks.fileName))
        let detBytes2 = try Data(contentsOf: detDir2.appendingPathComponent(SenderLinks.fileName))
        XCTAssertEqual(detBytes1, detBytes2, "output must be byte-for-byte deterministic regardless of input order")

        // Already-expired incoming item on a fresh dir succeeds without creating an empty file.
        let expiredOnlyDir = root.appendingPathComponent("expired-only")
        let expiredIncoming = SenderLinks.Item(room: room, source: makeSource(room: room, index: 88), observed: t0, avatar: Self.avatarAlpha)
        XCTAssertTrue(SenderLinks(stateDir: expiredOnlyDir).record([expiredIncoming], now: t0 + SenderLinks.retentionMs, while: { true }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredOnlyDir.path))
    }

    // MARK: - 6. Pause at Entry & Pause at Commit

    func testPauseAtEntryAndPauseAtCommitLeavesNoSideEffectsOrStaleTemps() throws {
        let root = try makeTempRoot("wx-pause")
        let room = "wx_amb_444444444444"
        let now = Self.baseNow
        let item1 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)
        let item2 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: now + 1, avatar: Self.avatarBeta)

        // 1. Pause at entry: nothing created.
        let dirEntry = root.appendingPathComponent("entry-paused")
        XCTAssertFalse(SenderLinks(stateDir: dirEntry).record([item1], now: now, while: { false }))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirEntry.path))

        // 2. Pause at commit during initial creation: target not created, zero stale temp files.
        let dirCreate = root.appendingPathComponent("create-paused")
        var createChecks = 0
        XCTAssertFalse(SenderLinks(stateDir: dirCreate).record([item1], now: now, while: {
            createChecks += 1
            return createChecks == 1
        }))
        XCTAssertGreaterThanOrEqual(createChecks, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dirCreate.appendingPathComponent(SenderLinks.fileName).path))
        if FileManager.default.fileExists(atPath: dirCreate.path) {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dirCreate.path), [])
        }

        // 3. Pause at commit during update: prior file untouched byte-for-byte, zero stale temp files.
        let dirUpdate = root.appendingPathComponent("update-paused")
        let updateFile = dirUpdate.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: dirUpdate)
        XCTAssertTrue(links.record([item1], now: now, while: { true }))
        let before = try Data(contentsOf: updateFile)

        var updateChecks = 0
        XCTAssertFalse(links.record([item2], now: now + 1, while: {
            updateChecks += 1
            return updateChecks == 1
        }))
        XCTAssertGreaterThanOrEqual(updateChecks, 2)
        XCTAssertEqual(try Data(contentsOf: updateFile), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dirUpdate.path), [SenderLinks.fileName])

        // 4. Pause during lock contention aborts promptly without waiting full lock timeout.
        let lockFD = Darwin.open(dirUpdate.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(lockFD, 0)
        defer { if lockFD >= 0 { _ = Darwin.close(lockFD) } }

        var contendedChecks = 0
        let start = Date()
        XCTAssertFalse(links.record([item2], now: now + 1, while: {
            contendedChecks += 1
            return contendedChecks <= 2
        }))
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        XCTAssertEqual(try Data(contentsOf: updateFile), before)
    }

    // MARK: - 7. Private 0700/0600, Owned 0755 Support, and Unsafe Permission Rejection

    func testPermissions0700AndOwned0755StateDirAndRejectsUnsafeModes() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-perms")
        let room = "wx_amb_555555555555"
        let now = Self.baseNow
        let item1 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)
        let item2 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: now + 1, avatar: Self.avatarBeta)

        // 1. Newly created nested stateDir gets exact 0o700 and file gets exact 0o600.
        let nestedParent = root.appendingPathComponent("plugin_state")
        let newStateDir = nestedParent.appendingPathComponent("rawmemory-connector-wechat")
        let newFile = newStateDir.appendingPathComponent(SenderLinks.fileName)
        XCTAssertTrue(SenderLinks(stateDir: newStateDir).record([item1], now: now, while: { true }))
        XCTAssertEqual(try posixStat(nestedParent.path).st_mode & 0o777, 0o700)
        XCTAssertEqual(try posixStat(newStateDir.path).st_mode & 0o777, 0o700)
        XCTAssertEqual(try posixStat(newFile.path).st_mode & 0o777, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: newStateDir.path), [SenderLinks.fileName])

        // 2. Pre-existing owner-owned 0o755 stateDir is supported with private 0o600 file.
        let dir755 = root.appendingPathComponent("owned-755")
        try fm.createDirectory(at: dir755, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(dir755.path, mode_t(0o755)), 0)
        let file755 = dir755.appendingPathComponent(SenderLinks.fileName)
        let links755 = SenderLinks(stateDir: dir755)
        XCTAssertTrue(links755.record([item1], now: now, while: { true }))
        XCTAssertEqual(try posixStat(file755.path).st_mode & 0o777, 0o600)
        XCTAssertTrue(links755.record([item2], now: now + 1, while: { true }))
        XCTAssertEqual(try posixStat(file755.path).st_mode & 0o777, 0o600)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir755.path), [SenderLinks.fileName])

        // 3. Non-private existing file modes inside 0o755 (or 0o700) dir fail closed and retain file.
        let savedBytes = try Data(contentsOf: file755)
        for badFileMode: mode_t in [0o644, 0o640, 0o604, 0o660, 0o666, 0o400, 0o700] {
            XCTAssertEqual(Darwin.chmod(file755.path, badFileMode), 0)
            let extra = SenderLinks.Item(room: room, source: makeSource(room: room, index: Int(badFileMode)), observed: now + 2, avatar: Self.avatarGamma)
            XCTAssertFalse(links755.record([extra], now: now + 2, while: { true }), "file mode \(String(badFileMode, radix: 8)) must fail closed")
            XCTAssertEqual(try Data(contentsOf: file755), savedBytes)
            XCTAssertEqual(try posixStat(file755.path).st_mode & 0o777, badFileMode)
        }
        XCTAssertEqual(Darwin.chmod(file755.path, mode_t(0o600)), 0)

        // 4. Writable-by-others or read-only stateDir modes fail closed and retain existing file.
        for badDirMode: mode_t in [0o775, 0o757, 0o777, 0o770, 0o707, 0o500] {
            XCTAssertEqual(Darwin.chmod(dir755.path, badDirMode), 0)
            let extra = SenderLinks.Item(room: room, source: makeSource(room: room, index: 900 + Int(badDirMode)), observed: now + 3, avatar: Self.avatarGamma)
            XCTAssertFalse(links755.record([extra], now: now + 3, while: { true }), "dir mode \(String(badDirMode, radix: 8)) must fail closed")
            XCTAssertEqual(Darwin.chmod(dir755.path, mode_t(0o755)), 0)
            XCTAssertEqual(try Data(contentsOf: file755), savedBytes)
        }
    }

    // MARK: - 8. Symlink, Hardlink, Special File & Ancestor Symlink Fail-Closed

    func testSymlinkHardlinkSpecialFileAndParentSymlinkFailClosed() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-unsafe")
        let outside = try makeTempRoot("wx-unsafe-outside")
        let room = "wx_amb_666666666666"
        let now = Self.baseNow
        let item = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)

        // 1. Symlinked target file (valid & dangling).
        let dir1 = root.appendingPathComponent("sym-target")
        try fm.createDirectory(at: dir1, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(dir1.path, mode_t(0o700)), 0)
        let sentinel = outside.appendingPathComponent("sentinel.json")
        try writePrivateFile(Data("{\"version\":1,\"salt\":\"\(String(repeating: "a", count: 64))\",\"rows\":[]}".utf8), to: sentinel)
        let linkPath = dir1.appendingPathComponent(SenderLinks.fileName)
        try fm.createSymbolicLink(at: linkPath, withDestinationURL: sentinel)
        XCTAssertFalse(SenderLinks(stateDir: dir1).record([item], now: now, while: { true }))
        XCTAssertEqual(try posixStat(linkPath.path).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try String(contentsOf: sentinel, encoding: .utf8), "{\"version\":1,\"salt\":\"\(String(repeating: "a", count: 64))\",\"rows\":[]}")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir1.path), [SenderLinks.fileName])

        // Dangling symlink target.
        try fm.removeItem(at: linkPath)
        let missingTarget = outside.appendingPathComponent("never-created.json")
        try fm.createSymbolicLink(at: linkPath, withDestinationURL: missingTarget)
        XCTAssertFalse(SenderLinks(stateDir: dir1).record([item], now: now, while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: missingTarget.path))
        XCTAssertEqual(try posixStat(linkPath.path).st_mode & S_IFMT, S_IFLNK)

        // 2. Hardlinked target file (st_nlink == 2).
        try fm.removeItem(at: linkPath)
        let hardOrigin = outside.appendingPathComponent("hard-origin.json")
        let validSeed = Data("{\"version\":1,\"salt\":\"\(String(repeating: "b", count: 64))\",\"rows\":[]}".utf8)
        try writePrivateFile(validSeed, to: hardOrigin)
        try fm.linkItem(at: hardOrigin, to: linkPath)
        XCTAssertEqual(try posixStat(linkPath.path).st_nlink, 2)
        XCTAssertFalse(SenderLinks(stateDir: dir1).record([item], now: now, while: { true }))
        XCTAssertEqual(try Data(contentsOf: hardOrigin), validSeed)
        XCTAssertEqual(try posixStat(linkPath.path).st_nlink, 2)

        // 3. Directory at target path.
        try fm.removeItem(at: linkPath)
        try fm.createDirectory(at: linkPath, withIntermediateDirectories: true)
        XCTAssertFalse(SenderLinks(stateDir: dir1).record([item], now: now, while: { true }))
        XCTAssertEqual(try posixStat(linkPath.path).st_mode & S_IFMT, S_IFDIR)

        // 4. FIFO at target path (must return promptly without blocking!).
        try fm.removeItem(at: linkPath)
        XCTAssertEqual(Darwin.mkfifo(linkPath.path, mode_t(0o600)), 0)
        let fifoStart = Date()
        XCTAssertFalse(SenderLinks(stateDir: dir1).record([item], now: now, while: { true }))
        XCTAssertLessThan(Date().timeIntervalSince(fifoStart), 1.0)
        XCTAssertEqual(try posixStat(linkPath.path).st_mode & S_IFMT, S_IFIFO)

        // 5. Symlinked stateDir (both existing and dangling).
        let outsideDir = outside.appendingPathComponent("real-dir")
        let existingNested = outsideDir.appendingPathComponent("existing-child")
        try fm.createDirectory(at: existingNested, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(outsideDir.path, mode_t(0o700)), 0)
        XCTAssertEqual(Darwin.chmod(existingNested.path, mode_t(0o700)), 0)

        let symState = root.appendingPathComponent("linked-state")
        try fm.createSymbolicLink(at: symState, withDestinationURL: outsideDir)
        XCTAssertFalse(SenderLinks(stateDir: symState).record([item], now: now, while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: outsideDir.appendingPathComponent(SenderLinks.fileName).path))

        // 6. Symlinked ancestor above BOTH existing child AND missing child!
        XCTAssertFalse(SenderLinks(stateDir: symState.appendingPathComponent("existing-child")).record([item], now: now, while: { true }))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: existingNested.path), [])
        XCTAssertFalse(SenderLinks(stateDir: symState.appendingPathComponent("missing-child")).record([item], now: now, while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: outsideDir.appendingPathComponent("missing-child").path))

        // 7. Regular file at stateDir path.
        let fileAsDir = root.appendingPathComponent("file-as-dir")
        try writePrivateFile(Data("x".utf8), to: fileAsDir)
        XCTAssertFalse(SenderLinks(stateDir: fileAsDir).record([item], now: now, while: { true }))
    }

    // MARK: - 9. Malformed, Oversized, Duplicate Keys & Corrupt Files Fail Closed & Retain

    func testMalformedOversizedDuplicateKeysAndCorruptFilesFailClosedAndRetain() throws {
        let root = try makeTempRoot("wx-corrupt")
        let dir = root.appendingPathComponent("state")
        let file = dir.appendingPathComponent(SenderLinks.fileName)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(dir.path, mode_t(0o700)), 0)

        let room = "wx_amb_777777777777"
        let now = Self.baseNow
        let item = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)
        let links = SenderLinks(stateDir: dir)

        let salt = String(repeating: "a", count: 64)
        let key1 = String(repeating: "1", count: 64)
        let av1 = String(repeating: "2", count: 64)
        let av2 = String(repeating: "3", count: 64)

        // Build > 4096 rows payload (4097 valid unique rows, still < maxFileBytes).
        let rows4097 = (0..<4097).map { i -> String in
            let k = String(format: "%064x", i)
            return "{\"key\":\"\(k)\",\"avatar\":\"\(av1)\",\"at\":\(now)}"
        }.joined(separator: ",")
        let tooManyRows = "{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[\(rows4097)]}"
        XCTAssertLessThan(tooManyRows.utf8.count, SenderLinks.maxFileBytes)

        // Build oversized file (maxFileBytes + 1 bytes).
        let padHeader = "{\"version\":1,\"salt\":\"\(salt)\",\"rows\":["
        let padFooter = "]}"
        let padCount = SenderLinks.maxFileBytes - padHeader.utf8.count - padFooter.utf8.count + 1
        var oversized = Data(padHeader.utf8)
        oversized.append(Data(repeating: 0x20, count: padCount))
        oversized.append(Data(padFooter.utf8))
        XCTAssertEqual(oversized.count, SenderLinks.maxFileBytes + 1)

        var bomData = Data([0xEF, 0xBB, 0xBF])
        bomData.append(Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[]}".utf8))

        let cases: [(String, Data)] = [
            ("empty", Data()),
            ("truncated", Data("{".utf8)),
            ("trailing-garbage", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[]} junk".utf8)),
            ("utf8-bom", bomData),
            ("wrong-version-2", Data("{\"version\":2,\"salt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("version-float", Data("{\"version\":1.0,\"salt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("version-bool", Data("{\"version\":true,\"salt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("version-string", Data("{\"version\":\"1\",\"salt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("extra-root-key", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[],\"extra\":1}".utf8)),
            ("missing-salt", Data("{\"version\":1,\"rows\":[]}".utf8)),
            ("dup-root-key", Data("{\"version\":1,\"version\":1,\"salt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("dup-root-key-escaped", Data("{\"version\":1,\"salt\":\"\(salt)\",\"\\u0073alt\":\"\(salt)\",\"rows\":[]}".utf8)),
            ("dup-row-obj-key", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"avatar\":\"\(av2)\",\"at\":\(now)}]}".utf8)),
            ("dup-row-entry-key", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":\(now)},{\"key\":\"\(key1)\",\"avatar\":\"\(av2)\",\"at\":\(now)}]}".utf8)),
            ("uppercase-salt", Data("{\"version\":1,\"salt\":\"\(String(repeating: "A", count: 64))\",\"rows\":[]}".utf8)),
            ("short-salt", Data("{\"version\":1,\"salt\":\"\(String(repeating: "a", count: 63))\",\"rows\":[]}".utf8)),
            ("uppercase-key", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(String(repeating: "A", count: 64))\",\"avatar\":\"\(av1)\",\"at\":\(now)}]}".utf8)),
            ("uppercase-avatar", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(String(repeating: "B", count: 64))\",\"at\":\(now)}]}".utf8)),
            ("float-at", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":\(now).0}]}".utf8)),
            ("exp-at", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":1.8e12}]}".utf8)),
            ("seconds-at", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":1800000000}]}".utf8)),
            ("zero-at", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":0}]}".utf8)),
            ("future-at", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":\(now + 1)}]}".utf8)),
            ("trailing-comma", Data("{\"version\":1,\"salt\":\"\(salt)\",\"rows\":[{\"key\":\"\(key1)\",\"avatar\":\"\(av1)\",\"at\":\(now)},]}".utf8)),
            ("too-many-rows-4097", Data(tooManyRows.utf8)),
            ("oversized-file", oversized),
        ]

        for (label, payload) in cases {
            try writePrivateFile(payload, to: file)
            XCTAssertFalse(links.record([item], now: now, while: { true }), "corrupt case '\(label)' must fail closed")
            XCTAssertEqual(try Data(contentsOf: file), payload, "corrupt case '\(label)' must be retained untouched for owner")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [SenderLinks.fileName])
        }
    }

    // MARK: - 10. Concurrent Writes, TOCTOU Defense & Crash Temp Cleanup

    func testConcurrentWritesTOCTOUAndCrashTempCleanup() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-concurrency")
        let room = "wx_amb_888888888888"
        let now = Self.baseNow

        // 1. Cooperative concurrent writes from 8 threads racing from a brand-new missing stateDir.
        let raceDir = root.appendingPathComponent("race-state")
        let raceFile = raceDir.appendingPathComponent(SenderLinks.fileName)
        let workers = 8
        let perWorker = 6
        let sharedConflictSrc = makeSource(room: room, index: 777_777)
        let resultsLock = NSLock()
        var okCount = 0

        DispatchQueue.concurrentPerform(iterations: workers) { workerIdx in
            let links = SenderLinks(stateDir: raceDir)
            var batch: [SenderLinks.Item] = (0..<perWorker).map { j in
                let idx = workerIdx * 100 + j
                return SenderLinks.Item(
                    room: room,
                    source: makeSource(room: room, index: idx),
                    observed: now - Int64(idx),
                    avatar: workerIdx.isMultiple(of: 2) ? Self.avatarAlpha : Self.avatarBeta
                )
            }
            // Workers 0 and 1 intentionally write conflicting avatars for the exact same receipt key.
            if workerIdx == 0 {
                batch.append(SenderLinks.Item(room: room, source: sharedConflictSrc, observed: now, avatar: Self.avatarAlpha))
            } else if workerIdx == 1 {
                batch.append(SenderLinks.Item(room: room, source: sharedConflictSrc, observed: now, avatar: Self.avatarBeta))
            }
            let ok = links.record(batch, now: now, while: { true })
            resultsLock.withLock { if ok { okCount += 1 } }
        }

        XCTAssertEqual(okCount, workers, "all cooperative concurrent writers must serialize without lost updates")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: raceDir.path), [SenderLinks.fileName])
        let raceObj = try parseJSONObject(try Data(contentsOf: raceFile))
        let raceSalt = try XCTUnwrap(raceObj["salt"] as? String)
        let raceRows = try XCTUnwrap(raceObj["rows"] as? [[String: Any]])
        XCTAssertEqual(raceRows.count, workers * perWorker + 1)
        let conflictKey = try computeExpectedKeyHex(saltHex: raceSalt, source: sharedConflictSrc, observed: now)
        let conflictRow = try XCTUnwrap(raceRows.first { ($0["key"] as? String) == conflictKey })
        XCTAssertEqual(conflictRow["avatar"] as? String, SenderLinks.ambiguousAvatar)

        // 2. TOCTOU external file appearing right before initial commit (RENAME_EXCL protection).
        let toctouCreateDir = root.appendingPathComponent("toctou-create")
        let toctouCreateFile = toctouCreateDir.appendingPathComponent(SenderLinks.fileName)
        let externalPayload = Data("{\"version\":1,\"salt\":\"\(String(repeating: "c", count: 64))\",\"rows\":[]}".utf8)
        var createStep = 0
        let item1 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)
        XCTAssertFalse(SenderLinks(stateDir: toctouCreateDir).record([item1], now: now, while: {
            createStep += 1
            if createStep == 2 {
                // Simulate uncooperative external writer creating sender_links.json right before commit.
                try? externalPayload.write(to: toctouCreateFile, options: .atomic)
                _ = Darwin.chmod(toctouCreateFile.path, mode_t(0o600))
            }
            return true
        }))
        XCTAssertEqual(try Data(contentsOf: toctouCreateFile), externalPayload)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: toctouCreateDir.path), [SenderLinks.fileName])

        // 3. TOCTOU external replacement right before update commit.
        let toctouUpdateDir = root.appendingPathComponent("toctou-update")
        let toctouUpdateFile = toctouUpdateDir.appendingPathComponent(SenderLinks.fileName)
        let updateLinks = SenderLinks(stateDir: toctouUpdateDir)
        XCTAssertTrue(updateLinks.record([item1], now: now, while: { true }))
        let externalUpdated = Data("{\"version\":1,\"salt\":\"\(String(repeating: "d", count: 64))\",\"rows\":[]}".utf8)
        let item2 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: now + 1, avatar: Self.avatarBeta)
        var updateStep = 0
        XCTAssertFalse(updateLinks.record([item2], now: now + 1, while: {
            updateStep += 1
            if updateStep == 2 {
                // Uncooperative writer atomically replaces sender_links.json with a new inode.
                try? externalUpdated.write(to: toctouUpdateFile, options: .atomic)
                _ = Darwin.chmod(toctouUpdateFile.path, mode_t(0o600))
            }
            return true
        }))
        XCTAssertEqual(try Data(contentsOf: toctouUpdateFile), externalUpdated)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: toctouUpdateDir.path), [SenderLinks.fileName])

        // 4. Crash recovery: stale owned `.sender_links.<32hex>.tmp` is cleaned on next valid write,
        // while unrelated files and symlinks in stateDir are never touched.
        let crashDir = root.appendingPathComponent("crash-state")
        let crashLinks = SenderLinks(stateDir: crashDir)
        XCTAssertTrue(crashLinks.record([item1], now: now, while: { true }))
        let staleTmp = crashDir.appendingPathComponent(".sender_links.0123456789abcdef0123456789abcdef.tmp")
        try writePrivateFile(Data("partial crash garbage".utf8), to: staleTmp, mode: 0o600)
        let unrelated = crashDir.appendingPathComponent("daemon_health.json")
        try writePrivateFile(Data("{\"status\":\"ok\"}".utf8), to: unrelated, mode: 0o600)
        let symTmp = crashDir.appendingPathComponent(".sender_links.fedcba9876543210fedcba9876543210.tmp")
        try fm.createSymbolicLink(at: symTmp, withDestinationURL: unrelated)

        XCTAssertTrue(crashLinks.record([item2], now: now + 1, while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: staleTmp.path), "stale owned temp file should be reaped")
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path), "unrelated state file must remain untouched")
        XCTAssertEqual(try posixStat(symTmp.path).st_mode & S_IFMT, S_IFLNK, "symlink temp must never be unlinked")

        // 5. Stuck external lock holder times out fail-closed instead of hanging, retaining file untouched.
        let lockBefore = try Data(contentsOf: crashDir.appendingPathComponent(SenderLinks.fileName))
        let stuckFD = Darwin.open(crashDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(stuckFD, 0)
        defer { if stuckFD >= 0 { _ = Darwin.close(stuckFD) } }
        let item3 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 3), observed: now + 2, avatar: Self.avatarGamma)
        let lockStart = Date()
        XCTAssertFalse(crashLinks.record([item3], now: now + 2, while: { true }))
        XCTAssertLessThan(Date().timeIntervalSince(lockStart), 3.0)
        XCTAssertEqual(try Data(contentsOf: crashDir.appendingPathComponent(SenderLinks.fileName)), lockBefore)
    }

    // MARK: - 11. Explicit Forget: New Salt on Fresh Opt-In, No Raw Changes, Owner-Private Corrupt Removal

    func testForgetResetsWithNewSaltPreservesRawAndAllowsOwnerPrivateCorruptRemoval() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-forget")
        let room = "wx_amb_999999999999"
        let now = Self.baseNow
        let src = makeSource(room: room, index: 42)
        let item = SenderLinks.Item(room: room, source: src, observed: now, avatar: Self.avatarAlpha)

        // 1. Missing directory is a successful no-op (creates nothing).
        let missingDir = root.appendingPathComponent("never-created")
        XCTAssertTrue(SenderLinks(stateDir: missingDir).forget(while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: missingDir.path))

        // 2. Existing safe directory (0o700 and owned 0o755) with missing file is a successful no-op.
        for mode: mode_t in [0o700, 0o755] {
            let emptyDir = root.appendingPathComponent("empty-\(String(mode, radix: 8))")
            try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            XCTAssertEqual(Darwin.chmod(emptyDir.path, mode), 0)
            XCTAssertTrue(SenderLinks(stateDir: emptyDir).forget(while: { true }))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: emptyDir.path), [])
        }

        // 3. Forget deletes ONLY sender_links.json; sibling state files and raw event logs remain untouched.
        let hubRoot = root.appendingPathComponent("hub")
        let stateDir = hubRoot.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        let rawDir = hubRoot.appendingPathComponent("raw")
        let rawEventsFile = rawDir.appendingPathComponent("2027-01-15.jsonl")
        let rawEventsData = Data("{\"source\":\"wechat\",\"kind\":\"visible_message\",\"provenance\":{\"source_id\":\"\(src)\"}}\n".utf8)
        try writePrivateFile(rawEventsData, to: rawEventsFile, mode: 0o600)

        let links = SenderLinks(stateDir: stateDir)
        let linksFile = stateDir.appendingPathComponent(SenderLinks.fileName)
        XCTAssertTrue(links.record([item], now: now, while: { true }))

        let healthSibling = stateDir.appendingPathComponent("daemon_health.json")
        let healthData = Data("{\"status\":\"ok\"}".utf8)
        try writePrivateFile(healthData, to: healthSibling, mode: 0o600)
        let revSibling = stateDir.appendingPathComponent("sender_revisions.json")
        let revData = Data("{\"day\":20833,\"marks\":{}}".utf8)
        try writePrivateFile(revData, to: revSibling, mode: 0o600)

        let firstObj = try parseJSONObject(try Data(contentsOf: linksFile))
        let salt1 = try XCTUnwrap(firstObj["salt"] as? String)
        let row1 = try XCTUnwrap((firstObj["rows"] as? [[String: Any]])?.first)
        let key1 = try XCTUnwrap(row1["key"] as? String)
        let av1 = try XCTUnwrap(row1["avatar"] as? String)

        XCTAssertTrue(links.forget(while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: linksFile.path), "sender_links.json must be deleted by forget")
        XCTAssertEqual(try Data(contentsOf: healthSibling), healthData, "sibling health file must remain untouched")
        XCTAssertEqual(try Data(contentsOf: revSibling), revData, "sibling revisions file must remain untouched")
        XCTAssertEqual(try Data(contentsOf: rawEventsFile), rawEventsData, "raw events must remain completely untouched")

        // 4. Fresh opt-in after reset starts a brand-new random salt (unlinkable key & avatar).
        XCTAssertTrue(links.record([item], now: now + 10, while: { true }))
        let secondObj = try parseJSONObject(try Data(contentsOf: linksFile))
        let salt2 = try XCTUnwrap(secondObj["salt"] as? String)
        let row2 = try XCTUnwrap((secondObj["rows"] as? [[String: Any]])?.first)
        let key2 = try XCTUnwrap(row2["key"] as? String)
        let av2 = try XCTUnwrap(row2["avatar"] as? String)
        XCTAssertNotEqual(salt2, salt1, "fresh opt-in after forget must generate a new random salt")
        XCTAssertNotEqual(key2, key1)
        XCTAssertNotEqual(av2, av1)
        XCTAssertEqual(key2, try computeExpectedKeyHex(saltHex: salt2, source: src, observed: now))
        XCTAssertEqual(try Data(contentsOf: rawEventsFile), rawEventsData)

        // 5. Explicit forget allows removing an owner-private (0o600) corrupt/empty/oversized/future file
        //    (whereas record fails closed and retains it), enabling clean recovery afterward.
        let oversizedCorrupt = Data(repeating: 0x78, count: SenderLinks.maxFileBytes + 128)
        let corruptPayloads: [(String, Data)] = [
            ("empty", Data()),
            ("truncated", Data("{".utf8)),
            ("dup-key", Data("{\"version\":1,\"version\":1,\"salt\":\"\(salt2)\",\"rows\":[]}".utf8)),
            ("oversized", oversizedCorrupt),
            ("future-row", Data("{\"version\":1,\"salt\":\"\(salt2)\",\"rows\":[{\"key\":\"\(key2)\",\"avatar\":\"\(av2)\",\"at\":\(now + 99_999)}]}".utf8)),
        ]
        for (label, payload) in corruptPayloads {
            try writePrivateFile(payload, to: linksFile, mode: 0o600)
            XCTAssertFalse(links.record([item], now: now + 20, while: { true }), "record must still fail closed on \(label)")
            XCTAssertEqual(try Data(contentsOf: linksFile), payload, "record must retain \(label) corrupt file")

            XCTAssertTrue(links.forget(while: { true }), "explicit forget must remove owner-private corrupt \(label)")
            XCTAssertFalse(fm.fileExists(atPath: linksFile.path))

            XCTAssertTrue(links.record([item], now: now + 20, while: { true }), "fresh opt-in after forgetting \(label) must succeed")
            let recovered = try parseJSONObject(try Data(contentsOf: linksFile))
            XCTAssertNotEqual(recovered["salt"] as? String, salt2)
        }
    }

    // MARK: - 12. Explicit Forget Refuses Revocation, Symlinks, Hard Links, Unsafe Paths & TOCTOU

    func testForgetRefusesRevocationSymlinksHardlinksUnsafePathsAndTOCTOU() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-forget-unsafe")
        let outside = try makeTempRoot("wx-forget-outside")
        let room = "wx_amb_abababababab"
        let now = Self.baseNow
        let item = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)

        let dir = root.appendingPathComponent("state")
        let file = dir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: dir)
        XCTAssertTrue(links.record([item], now: now, while: { true }))
        let original = try Data(contentsOf: file)

        // 1. Revoked at entry -> refused, file retained.
        XCTAssertFalse(links.forget(while: { false }))
        XCTAssertEqual(try Data(contentsOf: file), original)

        // 2. Revoked at commit -> refused, file retained.
        var checks = 0
        XCTAssertFalse(links.forget(while: {
            checks += 1
            return checks == 1
        }))
        XCTAssertGreaterThanOrEqual(checks, 2)
        XCTAssertEqual(try Data(contentsOf: file), original)

        // 3. Revoked while waiting on writer lock -> aborts promptly and retains file.
        do {
            let lockFD = Darwin.open(dir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
            XCTAssertGreaterThanOrEqual(lockFD, 0)
            defer { if lockFD >= 0 { _ = Darwin.close(lockFD) } }
            var lockChecks = 0
            let start = Date()
            XCTAssertFalse(links.forget(while: {
                lockChecks += 1
                return lockChecks <= 2
            }))
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
            XCTAssertEqual(try Data(contentsOf: file), original)
        }

        // 4. Non-private file modes -> refused, file retained untouched.
        for badFileMode: mode_t in [0o644, 0o640, 0o604, 0o660, 0o666, 0o400] {
            XCTAssertEqual(Darwin.chmod(file.path, badFileMode), 0)
            XCTAssertFalse(links.forget(while: { true }), "forget must refuse file mode \(String(badFileMode, radix: 8))")
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
        XCTAssertEqual(Darwin.chmod(file.path, mode_t(0o600)), 0)

        // 5. Unsafe stateDir modes -> refused, file retained untouched.
        for badDirMode: mode_t in [0o775, 0o757, 0o777, 0o770, 0o707, 0o500] {
            XCTAssertEqual(Darwin.chmod(dir.path, badDirMode), 0)
            XCTAssertFalse(links.forget(while: { true }), "forget must refuse dir mode \(String(badDirMode, radix: 8))")
            XCTAssertEqual(Darwin.chmod(dir.path, mode_t(0o700)), 0)
            XCTAssertEqual(try Data(contentsOf: file), original)
        }

        // 6. TOCTOU swap right before unlinkat (file replaced by symlink or new inode) -> refused.
        let outsideTarget = outside.appendingPathComponent("precious.json")
        let precious = Data("PRECIOUS".utf8)
        try writePrivateFile(precious, to: outsideTarget, mode: 0o600)
        var swapStep = 0
        XCTAssertFalse(links.forget(while: {
            swapStep += 1
            if swapStep == 2 {
                try? fm.removeItem(at: file)
                try? fm.createSymbolicLink(at: file, withDestinationURL: outsideTarget)
            }
            return true
        }))
        XCTAssertEqual(try posixStat(file.path).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), precious)

        // 7. Symlink target (valid and dangling) -> refused, symlink & target untouched.
        XCTAssertFalse(links.forget(while: { true }))
        XCTAssertEqual(try posixStat(file.path).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: outsideTarget), precious)

        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: outside.appendingPathComponent("dangling.json"))
        XCTAssertFalse(links.forget(while: { true }))
        XCTAssertEqual(try posixStat(file.path).st_mode & S_IFMT, S_IFLNK)

        // 8. Hard link target (st_nlink == 2) -> refused, both links retained.
        try fm.removeItem(at: file)
        let hardOrigin = outside.appendingPathComponent("hard-link.json")
        try writePrivateFile(original, to: hardOrigin, mode: 0o600)
        try fm.linkItem(at: hardOrigin, to: file)
        XCTAssertEqual(try posixStat(file.path).st_nlink, 2)
        XCTAssertFalse(links.forget(while: { true }))
        XCTAssertEqual(try posixStat(file.path).st_nlink, 2)
        XCTAssertEqual(try Data(contentsOf: hardOrigin), original)

        // 9. Directory and FIFO at target path -> refused promptly.
        try fm.removeItem(at: file)
        try fm.createDirectory(at: file, withIntermediateDirectories: true)
        XCTAssertFalse(links.forget(while: { true }))
        XCTAssertEqual(try posixStat(file.path).st_mode & S_IFMT, S_IFDIR)

        try fm.removeItem(at: file)
        XCTAssertEqual(Darwin.mkfifo(file.path, mode_t(0o600)), 0)
        let fifoStart = Date()
        XCTAssertFalse(links.forget(while: { true }))
        XCTAssertLessThan(Date().timeIntervalSince(fifoStart), 1.0)
        XCTAssertEqual(try posixStat(file.path).st_mode & S_IFMT, S_IFIFO)

        // 10. Symlinked stateDir and symlinked ancestor directory -> refused, real target untouched.
        let realOutsideDir = outside.appendingPathComponent("real-state")
        let realOutsideChild = realOutsideDir.appendingPathComponent("nested")
        try fm.createDirectory(at: realOutsideChild, withIntermediateDirectories: true)
        XCTAssertEqual(Darwin.chmod(realOutsideDir.path, mode_t(0o700)), 0)
        XCTAssertEqual(Darwin.chmod(realOutsideChild.path, mode_t(0o700)), 0)
        let realFile = realOutsideDir.appendingPathComponent(SenderLinks.fileName)
        let realChildFile = realOutsideChild.appendingPathComponent(SenderLinks.fileName)
        try writePrivateFile(original, to: realFile, mode: 0o600)
        try writePrivateFile(original, to: realChildFile, mode: 0o600)

        let symDir = root.appendingPathComponent("sym-state")
        try fm.createSymbolicLink(at: symDir, withDestinationURL: realOutsideDir)
        XCTAssertFalse(SenderLinks(stateDir: symDir).forget(while: { true }))
        XCTAssertEqual(try Data(contentsOf: realFile), original)
        XCTAssertFalse(SenderLinks(stateDir: symDir.appendingPathComponent("nested")).forget(while: { true }))
        XCTAssertEqual(try Data(contentsOf: realChildFile), original)

        // 11. Regular file at stateDir path and traversal path ("..") -> refused.
        let fileAsDir = root.appendingPathComponent("not-a-dir")
        try writePrivateFile(original, to: fileAsDir, mode: 0o600)
        XCTAssertFalse(SenderLinks(stateDir: fileAsDir).forget(while: { true }))
        XCTAssertEqual(try Data(contentsOf: fileAsDir), original)
        let traversalURL = URL(fileURLWithPath: realOutsideDir.path + "/../real-state")
        XCTAssertFalse(SenderLinks(stateDir: traversalURL).forget(while: { true }))
        XCTAssertEqual(try Data(contentsOf: realFile), original)
    }

    // MARK: - 13. Explicit Forget Clears Owned Stale Temps & Refuses Unsafe Matching Temps

    func testForgetClearsOwnedStaleTempFilesAndRefusesUnsafeMatchingTemps() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-forget-temps")
        let outside = try makeTempRoot("wx-forget-temps-outside")
        let room = "wx_amb_cdcdcdcdcdcd"
        let now = Self.baseNow
        let item = SenderLinks.Item(room: room, source: makeSource(room: room, index: 7), observed: now, avatar: Self.avatarAlpha)

        // 1. Repro Probe S2: forget removes sender_links.json AND owned exact `.sender_links.<32hex>.tmp`
        //    crash files (containing old salt/tokens), while preserving sibling state files and non-matching temps.
        let stateDir = root.appendingPathComponent("plugin_state/rawmemory-connector-wechat")
        let mainFile = stateDir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: stateDir)
        XCTAssertTrue(links.record([item], now: now, while: { true }))
        let oldData = try Data(contentsOf: mainFile)

        let staleTmp1 = stateDir.appendingPathComponent(".sender_links.0123456789abcdef0123456789abcdef.tmp")
        let staleTmp2 = stateDir.appendingPathComponent(".sender_links.abcdef0123456789abcdef0123456789.tmp")
        let unrelatedHealth = stateDir.appendingPathComponent("daemon_health.json")
        let nonMatchingTmp = stateDir.appendingPathComponent(".sender_links.not-a-32hex-name.tmp")
        try writePrivateFile(oldData, to: staleTmp1, mode: 0o600)
        try writePrivateFile(oldData, to: staleTmp2, mode: 0o600)
        try writePrivateFile(Data("{\"status\":\"ok\"}".utf8), to: unrelatedHealth, mode: 0o600)
        try writePrivateFile(Data("keep".utf8), to: nonMatchingTmp, mode: 0o600)

        XCTAssertTrue(links.forget(while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: mainFile.path))
        XCTAssertFalse(fm.fileExists(atPath: staleTmp1.path), "forget must clear owned stale temp file with prior salt")
        XCTAssertFalse(fm.fileExists(atPath: staleTmp2.path), "forget must clear all owned exact stale temp files")
        XCTAssertTrue(fm.fileExists(atPath: unrelatedHealth.path), "unrelated state file must stay untouched")
        XCTAssertTrue(fm.fileExists(atPath: nonMatchingTmp.path), "non-exact temp name must stay untouched")

        // 2. Missing sender_links.json with leftover owned stale temp -> forget still clears the stale temp.
        try writePrivateFile(oldData, to: staleTmp1, mode: 0o600)
        XCTAssertFalse(fm.fileExists(atPath: mainFile.path))
        XCTAssertTrue(links.forget(while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: staleTmp1.path), "forget must clear stale temp even when main file is absent")

        // 3. Corrupt owner-private main file + owned stale temp:
        //    record fails closed and retains BOTH (never auto-deletes on read/record failure),
        //    then explicit forget removes BOTH cleanly so fresh opt-in starts with a new salt.
        let corruptBytes = Data("{corrupt".utf8)
        try writePrivateFile(corruptBytes, to: mainFile, mode: 0o600)
        try writePrivateFile(oldData, to: staleTmp1, mode: 0o600)
        XCTAssertFalse(links.record([item], now: now + 1, while: { true }))
        XCTAssertEqual(try Data(contentsOf: mainFile), corruptBytes)
        XCTAssertEqual(try Data(contentsOf: staleTmp1), oldData, "record failure must not auto-delete stale temp")

        XCTAssertTrue(links.forget(while: { true }))
        XCTAssertFalse(fm.fileExists(atPath: mainFile.path))
        XCTAssertFalse(fm.fileExists(atPath: staleTmp1.path))

        // 4. Revocation at commit retains both main file and owned stale temp untouched.
        XCTAssertTrue(links.record([item], now: now + 2, while: { true }))
        let currentData = try Data(contentsOf: mainFile)
        try writePrivateFile(currentData, to: staleTmp1, mode: 0o600)
        var checks = 0
        XCTAssertFalse(links.forget(while: {
            checks += 1
            return checks == 1
        }))
        XCTAssertEqual(try Data(contentsOf: mainFile), currentData)
        XCTAssertEqual(try Data(contentsOf: staleTmp1), currentData)

        // 5. Unsafe exact-name temp entries (symlink, hardlink, 0o644 non-private, directory):
        //    forget refuses with clear error (false), never traverses symlinks, leaves unsafe temp & target untouched.
        try fm.removeItem(at: staleTmp1)
        let outsideSentinel = outside.appendingPathComponent("sentinel.dat")
        let sentinelData = Data("OUTSIDE-SENTINEL".utf8)
        try writePrivateFile(sentinelData, to: outsideSentinel, mode: 0o600)

        // 5a. Symlink matching exact temp name.
        try fm.createSymbolicLink(at: staleTmp1, withDestinationURL: outsideSentinel)
        XCTAssertFalse(links.forget(while: { true }), "forget must refuse symlink matching exact temp name")
        XCTAssertEqual(try posixStat(staleTmp1.path).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: outsideSentinel), sentinelData)
        XCTAssertEqual(try Data(contentsOf: mainFile), currentData)
        try fm.removeItem(at: staleTmp1)

        // 5b. Hardlink matching exact temp name.
        try fm.linkItem(at: outsideSentinel, to: staleTmp1)
        XCTAssertEqual(try posixStat(staleTmp1.path).st_nlink, 2)
        XCTAssertFalse(links.forget(while: { true }), "forget must refuse hardlink matching exact temp name")
        XCTAssertEqual(try posixStat(staleTmp1.path).st_nlink, 2)
        XCTAssertEqual(try Data(contentsOf: outsideSentinel), sentinelData)
        try fm.removeItem(at: staleTmp1)

        // 5c. Group/world-readable (0o644) temp matching exact temp name.
        try writePrivateFile(currentData, to: staleTmp1, mode: 0o644)
        XCTAssertFalse(links.forget(while: { true }), "forget must refuse non-private 0o644 temp file")
        XCTAssertEqual(try Data(contentsOf: staleTmp1), currentData)
        try fm.removeItem(at: staleTmp1)

        // 5d. Directory matching exact temp name.
        try fm.createDirectory(at: staleTmp1, withIntermediateDirectories: true)
        XCTAssertFalse(links.forget(while: { true }), "forget must refuse directory matching exact temp name")
        XCTAssertEqual(try posixStat(staleTmp1.path).st_mode & S_IFMT, S_IFDIR)
        try fm.removeItem(at: staleTmp1)

        // 6. TOCTOU swap of owned stale temp to symlink right before forget unlink -> refused, target untouched.
        try writePrivateFile(currentData, to: staleTmp1, mode: 0o600)
        var swapStep = 0
        XCTAssertFalse(links.forget(while: {
            swapStep += 1
            if swapStep == 2 {
                try? fm.removeItem(at: staleTmp1)
                try? fm.createSymbolicLink(at: staleTmp1, withDestinationURL: outsideSentinel)
            }
            return true
        }))
        XCTAssertEqual(try posixStat(staleTmp1.path).st_mode & S_IFMT, S_IFLNK)
        XCTAssertEqual(try Data(contentsOf: outsideSentinel), sentinelData)
        XCTAssertEqual(try Data(contentsOf: mainFile), currentData)
    }

    // MARK: - 14. Parent Directory 0o775 Parity With Python group_sources.py & TOCTOU Parent Widening

    func testParentDirectory0775ParityWithPythonAndTOCTOUParentWidening() throws {
        let fm = FileManager.default
        let root = try makeTempRoot("wx-parent-parity")
        let room = "wx_amb_efefefefefef"
        let now = Self.baseNow
        let item1 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 1), observed: now, avatar: Self.avatarAlpha)
        let item2 = SenderLinks.Item(room: room, source: makeSource(room: room, index: 2), observed: now + 1, avatar: Self.avatarBeta)

        let pluginState = root.appendingPathComponent("plugin_state")
        let stateDir = pluginState.appendingPathComponent("rawmemory-connector-wechat")
        let file = stateDir.appendingPathComponent(SenderLinks.fileName)
        let links = SenderLinks(stateDir: stateDir)

        // 1. Repro Probe S4: group-writable 0o775 (and 0o770, 0o757, 0o777) plugin_state parent
        //    must fail closed on record even before stateDir exists, and on existing stateDir.
        try fm.createDirectory(at: pluginState, withIntermediateDirectories: true)
        for badParentMode: mode_t in [0o775, 0o770, 0o757, 0o777] {
            XCTAssertEqual(Darwin.chmod(pluginState.path, badParentMode), 0)
            XCTAssertFalse(links.record([item1], now: now, while: { true }),
                           "record must reject missing stateDir under \(String(badParentMode, radix: 8)) parent")
            XCTAssertFalse(fm.fileExists(atPath: stateDir.path))
        }

        // 2. Owner-owned 0o700 and 0o755 on both plugin_state parent and stateDir are preserved and succeed.
        try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        for parentMode: mode_t in [0o700, 0o755] {
            for dirMode: mode_t in [0o700, 0o755] {
                XCTAssertEqual(Darwin.chmod(pluginState.path, parentMode), 0)
                XCTAssertEqual(Darwin.chmod(stateDir.path, dirMode), 0)
                XCTAssertTrue(links.record([item1], now: now, while: { true }),
                              "record must succeed with parent=\(String(parentMode, radix: 8)) stateDir=\(String(dirMode, radix: 8))")
                XCTAssertEqual(try posixStat(file.path).st_mode & 0o777, 0o600)
                XCTAssertTrue(links.forget(while: { true }),
                              "forget must succeed with parent=\(String(parentMode, radix: 8)) stateDir=\(String(dirMode, radix: 8))")
                XCTAssertFalse(fm.fileExists(atPath: file.path))
            }
        }

        // 3. Existing valid ledger under 0o775/0o770/0o757/0o777 parent: both record and forget fail closed and retain file.
        XCTAssertEqual(Darwin.chmod(pluginState.path, mode_t(0o700)), 0)
        XCTAssertEqual(Darwin.chmod(stateDir.path, mode_t(0o700)), 0)
        XCTAssertTrue(links.record([item1], now: now, while: { true }))
        let savedBytes = try Data(contentsOf: file)

        for badParentMode: mode_t in [0o775, 0o770, 0o757, 0o777] {
            XCTAssertEqual(Darwin.chmod(pluginState.path, badParentMode), 0)
            XCTAssertFalse(links.record([item2], now: now + 1, while: { true }),
                           "record must reject existing stateDir under \(String(badParentMode, radix: 8)) parent")
            XCTAssertFalse(links.forget(while: { true }),
                           "forget must reject existing stateDir under \(String(badParentMode, radix: 8)) parent")
            XCTAssertEqual(Darwin.chmod(pluginState.path, mode_t(0o700)), 0)
            XCTAssertEqual(try Data(contentsOf: file), savedBytes)
        }

        // 4. TOCTOU parent widening (0o700 -> 0o775) right before commit aborts both record and forget cleanly.
        var recordStep = 0
        XCTAssertFalse(links.record([item2], now: now + 1, while: {
            recordStep += 1
            if recordStep == 2 {
                _ = Darwin.chmod(pluginState.path, mode_t(0o775))
            }
            return true
        }))
        XCTAssertEqual(Darwin.chmod(pluginState.path, mode_t(0o700)), 0)
        XCTAssertEqual(try Data(contentsOf: file), savedBytes)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: stateDir.path), [SenderLinks.fileName])

        var forgetStep = 0
        XCTAssertFalse(links.forget(while: {
            forgetStep += 1
            if forgetStep == 2 {
                _ = Darwin.chmod(pluginState.path, mode_t(0o775))
            }
            return true
        }))
        XCTAssertEqual(Darwin.chmod(pluginState.path, mode_t(0o700)), 0)
        XCTAssertEqual(try Data(contentsOf: file), savedBytes)
    }
}
