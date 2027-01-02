import CryptoKit
import Darwin
import Foundation

/// Local-only persistent evidence sidecar (`<stateDir>/sender_links.json`) binding confirmed OCR
/// receipts to room-scoped, keyed opaque avatar equivalence tokens.
/// Stores only a per-store random 32-byte salt and HMAC-SHA256 tokens — never plaintext room IDs,
/// source IDs, sender names, raw avatar digests, pixels, or message text.
struct SenderLinks: Sendable {
    struct Item: Equatable, Sendable {
        let room: String
        let source: String
        let observed: Int64
        let avatar: NativeWeChatOCRSensor.PeerAvatar

        init(room: String, source: String, observed: Int64, avatar: NativeWeChatOCRSensor.PeerAvatar) {
            self.room = room
            self.source = source
            self.observed = observed
            self.avatar = avatar
        }
    }

    static let schemaVersion = 1
    static let fileName = "sender_links.json"
    static let retentionMs: Int64 = 30 * 24 * 60 * 60 * 1000
    static let maxRows = 4096
    static let maxFileBytes = 1_048_576
    static let minRealTimestampMs: Int64 = 946_684_800_000
    static let maxRealTimestampMs: Int64 = 4_102_444_800_000
    static let ambiguousAvatar = String(repeating: "0", count: 64)

    private static let lockTimeoutNanoseconds: UInt64 = 1_500_000_000
    private static let lockBackoffMicroseconds: useconds_t = 5_000
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let tempPrefix = ".sender_links."
    private static let tempSuffix = ".tmp"
    private static let tempNameLength = tempPrefix.utf8.count + 32 + tempSuffix.utf8.count

    private let stateDir: URL

    init(stateDir: URL) {
        self.stateDir = stateDir
    }

    private struct Row: Equatable {
        let key: String
        let avatar: String
        let at: Int64
    }

    private struct Store: Equatable {
        let saltHex: String
        let saltBytes: Data
        let rows: [Row]
    }

    private struct DirIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t

        init(_ st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
        }
    }

    private struct FileIdentity: Equatable {
        let dev: dev_t
        let ino: ino_t
        let size: off_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        init(_ st: stat) {
            self.dev = st.st_dev
            self.ino = st.st_ino
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
            self.ctimeSec = st.st_ctimespec.tv_sec
            self.ctimeNsec = st.st_ctimespec.tv_nsec
        }
    }

    private enum DirectoryOpenResult {
        case locked(fd: Int32, identity: DirIdentity)
        case missing
        case unsafe
    }

    private enum ExistingFileState {
        case missing
        case present(Store, FileIdentity, Data)
        case unsafe
    }

    private enum TargetExpectation {
        case missing
        case present(FileIdentity)
    }

    /// Record confirmed OCR avatar link items atomically into `<stateDir>/sender_links.json`.
    /// Fails closed and retains any existing file untouched on validation, permission, symlink,
    /// hardlink, TOCTOU, time anomaly, duplicate key, oversized, malformed, or pause failures.
    func record(_ items: [Item], now: Int64, while permitted: () -> Bool) -> Bool {
        guard permitted(), Self.isValidTimestamp(now) else { return false }
        for item in items {
            guard Self.isValidItem(item, now: now) else { return false }
        }
        guard let components = Self.canonicalPathComponents(for: stateDir) else { return false }

        let activeItems = items.filter { now - $0.observed < Self.retentionMs }
        let createMissingDir = !activeItems.isEmpty

        let dirfd: Int32
        let dirIdentity: DirIdentity
        switch Self.openStateDirLocked(
            components: components,
            createMissing: createMissingDir,
            permitted: permitted
        ) {
        case .missing:
            return permitted()
        case .unsafe:
            return false
        case .locked(let fd, let id):
            dirfd = fd
            dirIdentity = id
        }
        defer { _ = Darwin.close(dirfd) }

        let existing = Self.readExistingStore(in: dirfd, now: now)
        let saltHex: String
        let saltBytes: Data
        let existingRows: [Row]
        let existingBytes: Data?
        let targetExpectation: TargetExpectation

        switch existing {
        case .unsafe:
            return false
        case .missing:
            if activeItems.isEmpty {
                guard permitted(),
                      Self.verifyDirAndTargetUnchanged(
                        dirfd: dirfd,
                        components: components,
                        dirIdentity: dirIdentity,
                        expectation: .missing
                      )
                else { return false }
                Self.cleanupStaleTempFiles(in: dirfd)
                return true
            }
            guard let generated = Self.generateSalt() else { return false }
            saltHex = generated.hex
            saltBytes = generated.bytes
            existingRows = []
            existingBytes = nil
            targetExpectation = .missing
        case .present(let store, let fileIdentity, let rawBytes):
            saltHex = store.saltHex
            saltBytes = store.saltBytes
            existingRows = store.rows
            existingBytes = rawBytes
            targetExpectation = .present(fileIdentity)
        }

        guard let nextRows = Self.mergeRows(
            existing: existingRows,
            incoming: activeItems,
            saltBytes: saltBytes,
            now: now
        ) else { return false }

        let outputData = Self.serializeCompact(saltHex: saltHex, rows: nextRows)
        guard outputData.count <= Self.maxFileBytes else { return false }

        if let existingBytes, existingBytes == outputData {
            guard permitted(),
                  Self.verifyDirAndTargetUnchanged(
                    dirfd: dirfd,
                    components: components,
                    dirIdentity: dirIdentity,
                    expectation: targetExpectation
                  )
            else { return false }
            Self.cleanupStaleTempFiles(in: dirfd)
            return true
        }

        guard Self.commitAtomic(
            data: outputData,
            in: dirfd,
            components: components,
            dirIdentity: dirIdentity,
            expectation: targetExpectation,
            permitted: permitted
        ) else {
            return false
        }

        Self.cleanupStaleTempFiles(in: dirfd)
        return true
    }

    /// Explicit owner-confirmed reset: deletes `<stateDir>/sender_links.json` and any owned exact
    /// `.sender_links.<32hex>.tmp` crash temp files under the same private directory checks and
    /// writer lock. Missing directory or file is a successful no-op. Refuses symlinks, hard links,
    /// unsafe paths/parents, non-private files, unsafe matching temp entries, TOCTOU swaps, or
    /// revocation; allows removing an owner-private (`0600`) corrupt/oversized regular file.
    func forget(while permitted: () -> Bool) -> Bool {
        guard permitted() else { return false }
        guard let components = Self.canonicalPathComponents(for: stateDir) else { return false }

        let dirfd: Int32
        let dirIdentity: DirIdentity
        switch Self.openStateDirLocked(
            components: components,
            createMissing: false,
            permitted: permitted
        ) {
        case .missing:
            return permitted()
        case .unsafe:
            return false
        case .locked(let fd, let id):
            dirfd = fd
            dirIdentity = id
        }
        defer { _ = Darwin.close(dirfd) }

        let targetExpectation: TargetExpectation
        var targetSt = stat()
        if Darwin.fstatat(dirfd, Self.fileName, &targetSt, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { return false }
            targetExpectation = .missing
        } else {
            guard Self.isOwnerPrivateRegularFile(targetSt) else { return false }
            targetExpectation = .present(FileIdentity(targetSt))
        }

        guard let ownedTemps = Self.inspectOwnedStaleTempFiles(in: dirfd) else {
            return false
        }

        guard permitted(),
              Self.verifyDirAndTargetUnchanged(
                dirfd: dirfd,
                components: components,
                dirIdentity: dirIdentity,
                expectation: targetExpectation
              ),
              Self.verifyOwnedStaleTempFilesUnchanged(ownedTemps, in: dirfd)
        else { return false }

        var unlinkedAny = false
        if case .present = targetExpectation {
            guard Darwin.unlinkat(dirfd, Self.fileName, 0) == 0 else { return false }
            unlinkedAny = true
        }
        for temp in ownedTemps {
            var curSt = stat()
            guard Darwin.fstatat(dirfd, temp.name, &curSt, AT_SYMLINK_NOFOLLOW) == 0,
                  Self.isOwnedStaleTempFile(curSt),
                  FileIdentity(curSt) == temp.identity,
                  Darwin.unlinkat(dirfd, temp.name, 0) == 0
            else { return false }
            unlinkedAny = true
        }
        if unlinkedAny {
            _ = Darwin.fsync(dirfd)
        }
        return true
    }

    // MARK: - Pure Validation, Crypto, Merge & Serialization

    private static func isValidTimestamp(_ ms: Int64) -> Bool {
        ms >= minRealTimestampMs && ms <= maxRealTimestampMs
    }

    private static func isLowerHexByte(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
    }

    private static func isValidRoom(_ room: String) -> Bool {
        guard !room.isEmpty, room.utf8.count <= 256 else { return false }
        for scalar in room.unicodeScalars {
            if scalar.value < 0x20 || (scalar.value >= 0x7F && scalar.value <= 0x9F)
                || scalar == ":" || scalar.properties.isWhitespace {
                return false
            }
        }
        return true
    }

    private static func isValidSource(_ source: String, room: String) -> Bool {
        let prefix = "wechat:\(room):ocr:"
        guard source.hasPrefix(prefix) else { return false }
        let suffix = source.utf8.dropFirst(prefix.utf8.count)
        return suffix.count == 20 && suffix.allSatisfy(isLowerHexByte)
    }

    private static func isValidItem(_ item: Item, now: Int64) -> Bool {
        isValidRoom(item.room)
            && isValidSource(item.source, room: item.room)
            && isValidTimestamp(item.observed)
            && item.observed <= now
    }

    private static func lowerHex(_ bytes: some Sequence<UInt8>, count: Int) -> String {
        var out = [UInt8](repeating: 0, count: count * 2)
        var i = 0
        for byte in bytes {
            out[i] = hexDigits[Int(byte >> 4)]
            out[i + 1] = hexDigits[Int(byte & 0x0F)]
            i += 2
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func generateSalt() -> (hex: String, bytes: Data)? {
        let key = SymmetricKey(size: .bits256)
        let bytes = key.withUnsafeBytes { Data($0) }
        guard bytes.count == 32, bytes.contains(where: { $0 != 0 }) else { return nil }
        return (lowerHex(bytes, count: 32), bytes)
    }

    private static func receiptKey(saltBytes: Data, source: String, observed: Int64) -> String {
        var mac = HMAC<SHA256>(key: SymmetricKey(data: saltBytes))
        mac.update(data: Data("receipt\u{001F}".utf8))
        mac.update(data: Data(source.utf8))
        mac.update(data: Data("\u{001F}".utf8))
        mac.update(data: Data(String(observed).utf8))
        return lowerHex(mac.finalize(), count: 32)
    }

    private static func mergeRows(
        existing: [Row],
        incoming: [Item],
        saltBytes: Data,
        now: Int64
    ) -> [Row]? {
        var byKey: [String: Row] = [:]
        byKey.reserveCapacity(min(maxRows + incoming.count, maxRows * 2))

        for row in existing where now - row.at < retentionMs {
            byKey[row.key] = row
        }

        for item in incoming {
            let keyHex = receiptKey(saltBytes: saltBytes, source: item.source, observed: item.observed)
            guard let avatarHex = item.avatar.keyedToken(salt: saltBytes, room: item.room),
                  avatarHex.utf8.count == 64,
                  avatarHex.utf8.allSatisfy(isLowerHexByte)
            else { return nil }

            if let prior = byKey[keyHex] {
                if prior.avatar == avatarHex && prior.at == item.observed {
                    continue
                }
                byKey[keyHex] = Row(
                    key: keyHex,
                    avatar: ambiguousAvatar,
                    at: max(prior.at, item.observed)
                )
            } else {
                byKey[keyHex] = Row(key: keyHex, avatar: avatarHex, at: item.observed)
            }
        }

        var result = Array(byKey.values)
        result.sort { lhs, rhs in
            if lhs.at != rhs.at { return lhs.at > rhs.at }
            return lhs.key < rhs.key
        }
        if result.count > maxRows {
            result.removeSubrange(maxRows...)
        }
        return result
    }

    private static func serializeCompact(saltHex: String, rows: [Row]) -> Data {
        var out = Data()
        out.reserveCapacity(98 + rows.count * 172)
        out.append(contentsOf: "{\"version\":1,\"salt\":\"".utf8)
        out.append(contentsOf: saltHex.utf8)
        out.append(contentsOf: "\",\"rows\":[".utf8)
        for (idx, row) in rows.enumerated() {
            if idx > 0 { out.append(0x2C) } // ','
            out.append(contentsOf: "{\"key\":\"".utf8)
            out.append(contentsOf: row.key.utf8)
            out.append(contentsOf: "\",\"avatar\":\"".utf8)
            out.append(contentsOf: row.avatar.utf8)
            out.append(contentsOf: "\",\"at\":".utf8)
            out.append(contentsOf: String(row.at).utf8)
            out.append(0x7D) // '}'
        }
        out.append(contentsOf: "]}".utf8)
        return out
    }

    // MARK: - Filesystem Path Traversal, Locking, TOCTOU & Atomic Commit

    private static func isVerifiedMacOSRootSymlink(_ name: String) -> Bool {
        let linkPath = "/\(name)"
        var st = stat()
        guard Darwin.lstat(linkPath, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFLNK,
              st.st_uid == 0
        else { return false }
        var buf = [CChar](repeating: 0, count: 64)
        let n = Darwin.readlink(linkPath, &buf, buf.count - 1)
        guard n > 0 else { return false }
        buf[n] = 0
        return String(cString: buf) == "private/\(name)"
    }

    private static func canonicalPathComponents(for url: URL) -> [String]? {
        guard url.isFileURL else { return nil }
        let raw = url.path
        guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { return nil }
        var parts: [String] = []
        for sub in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if sub == ".." { return nil }
            if sub == "." { continue }
            parts.append(String(sub))
        }
        guard parts.count >= 2 else { return nil }
        if ["var", "tmp", "etc"].contains(parts[0]), isVerifiedMacOSRootSymlink(parts[0]) {
            parts.insert("private", at: 0)
        }
        return parts
    }

    private static func isSafeAncestorDir(_ st: stat) -> Bool {
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        let worldWritable = (st.st_mode & 0o002) != 0
        let rootSticky = st.st_uid == 0 && (st.st_mode & S_ISVTX) != 0
        return !worldWritable || rootSticky
    }

    private static func isSafeImmediateParentDir(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFDIR
            && st.st_uid == Darwin.geteuid()
            && (st.st_mode & 0o022) == 0
            && (st.st_mode & 0o6000) == 0
    }

    private static func isSafeStateDir(_ st: stat) -> Bool {
        guard (st.st_mode & S_IFMT) == S_IFDIR,
              st.st_uid == Darwin.geteuid(),
              (st.st_mode & 0o700) == 0o700,
              (st.st_mode & 0o022) == 0,
              (st.st_mode & 0o6000) == 0
        else { return false }
        return true
    }

    private static func isOwnerPrivateRegularFile(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFREG
            && st.st_nlink == 1
            && st.st_uid == Darwin.geteuid()
            && (st.st_mode & 0o7777) == 0o600
    }

    private static func isOwnedStaleTempFile(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFREG
            && st.st_nlink == 1
            && st.st_uid == Darwin.geteuid()
            && (st.st_mode & 0o7177) == 0
    }

    private static func openStateDirLocked(
        components: [String],
        createMissing: Bool,
        permitted: () -> Bool
    ) -> DirectoryOpenResult {
        var curFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard curFD >= 0 else { return .unsafe }

        // Walk all ancestor directories strictly without following symlinks.
        for idx in 0..<(components.count - 1) {
            let part = components[idx]
            var nextFD = Darwin.openat(curFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            var didCreate = false
            if nextFD < 0 {
                if errno != ENOENT {
                    _ = Darwin.close(curFD)
                    return .unsafe
                }
                if !createMissing {
                    _ = Darwin.close(curFD)
                    return .missing
                }
                if Darwin.mkdirat(curFD, part, mode_t(0o700)) == 0 {
                    didCreate = true
                } else if errno != EEXIST {
                    _ = Darwin.close(curFD)
                    return .unsafe
                }
                nextFD = Darwin.openat(curFD, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard nextFD >= 0 else {
                    _ = Darwin.close(curFD)
                    return .unsafe
                }
            }
            _ = Darwin.close(curFD)
            var st = stat()
            guard Darwin.fstat(nextFD, &st) == 0 else {
                _ = Darwin.close(nextFD)
                return .unsafe
            }
            if didCreate {
                guard (st.st_mode & S_IFMT) == S_IFDIR,
                      st.st_uid == Darwin.geteuid(),
                      (st.st_mode & 0o077) == 0
                else {
                    _ = Darwin.close(nextFD)
                    return .unsafe
                }
                if (st.st_mode & 0o700) != 0o700 {
                    guard Darwin.fchmod(nextFD, mode_t(0o700)) == 0,
                          Darwin.fstat(nextFD, &st) == 0
                    else {
                        _ = Darwin.close(nextFD)
                        return .unsafe
                    }
                }
            }
            let safeDir = (idx == components.count - 2)
                ? isSafeImmediateParentDir(st)
                : isSafeAncestorDir(st)
            guard safeDir else {
                _ = Darwin.close(nextFD)
                return .unsafe
            }
            curFD = nextFD
        }

        // Open leaf stateDir with atomic O_EXLOCK | O_NONBLOCK (interoperable with flock(2)).
        let leaf = components[components.count - 1]
        defer { _ = Darwin.close(curFD) }

        let lockFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
        let deadline = DispatchTime.now().uptimeNanoseconds &+ lockTimeoutNanoseconds
        var didCreateLeaf = false
        var leafFD: Int32 = -1

        while true {
            leafFD = Darwin.openat(curFD, leaf, lockFlags)
            if leafFD >= 0 { break }
            let err = errno
            if err == EINTR { continue }
            if err == ENOENT {
                if !createMissing { return .missing }
                if Darwin.mkdirat(curFD, leaf, mode_t(0o700)) == 0 {
                    didCreateLeaf = true
                    continue
                }
                if errno == EEXIST { continue }
                return .unsafe
            }
            if err == EAGAIN || err == EWOULDBLOCK {
                guard permitted(), DispatchTime.now().uptimeNanoseconds < deadline else {
                    return .unsafe
                }
                Darwin.usleep(lockBackoffMicroseconds)
                continue
            }
            return .unsafe
        }

        var dirSt = stat()
        guard Darwin.fstat(leafFD, &dirSt) == 0 else {
            _ = Darwin.close(leafFD)
            return .unsafe
        }
        if didCreateLeaf {
            guard (dirSt.st_mode & S_IFMT) == S_IFDIR,
                  dirSt.st_uid == Darwin.geteuid(),
                  (dirSt.st_mode & 0o077) == 0
            else {
                _ = Darwin.close(leafFD)
                return .unsafe
            }
            if (dirSt.st_mode & 0o700) != 0o700 {
                guard Darwin.fchmod(leafFD, mode_t(0o700)) == 0,
                      Darwin.fstat(leafFD, &dirSt) == 0
                else {
                    _ = Darwin.close(leafFD)
                    return .unsafe
                }
            }
        }
        guard isSafeStateDir(dirSt) else {
            _ = Darwin.close(leafFD)
            return .unsafe
        }
        return .locked(fd: leafFD, identity: DirIdentity(dirSt))
    }

    private static func verifyDirStillAtCanonicalPath(
        components: [String],
        expected: DirIdentity
    ) -> Bool {
        var curFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard curFD >= 0 else { return false }
        for idx in 0..<components.count {
            let nextFD = Darwin.openat(curFD, components[idx], O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            _ = Darwin.close(curFD)
            guard nextFD >= 0 else { return false }
            var st = stat()
            guard Darwin.fstat(nextFD, &st) == 0 else {
                _ = Darwin.close(nextFD)
                return false
            }
            if idx < components.count - 2 {
                guard isSafeAncestorDir(st) else {
                    _ = Darwin.close(nextFD)
                    return false
                }
            } else if idx == components.count - 2 {
                guard isSafeImmediateParentDir(st) else {
                    _ = Darwin.close(nextFD)
                    return false
                }
            } else {
                let ok = isSafeStateDir(st) && DirIdentity(st) == expected
                _ = Darwin.close(nextFD)
                return ok
            }
            curFD = nextFD
        }
        _ = Darwin.close(curFD)
        return false
    }

    private static func verifyDirAndTargetUnchanged(
        dirfd: Int32,
        components: [String],
        dirIdentity: DirIdentity,
        expectation: TargetExpectation
    ) -> Bool {
        var dirSt = stat()
        guard Darwin.fstat(dirfd, &dirSt) == 0,
              isSafeStateDir(dirSt),
              DirIdentity(dirSt) == dirIdentity,
              verifyDirStillAtCanonicalPath(components: components, expected: dirIdentity)
        else { return false }

        var targetSt = stat()
        let rc = Darwin.fstatat(dirfd, fileName, &targetSt, AT_SYMLINK_NOFOLLOW)
        switch expectation {
        case .missing:
            return rc != 0 && errno == ENOENT
        case .present(let before):
            return rc == 0 && isOwnerPrivateRegularFile(targetSt) && FileIdentity(targetSt) == before
        }
    }

    private static func readExistingStore(in dirfd: Int32, now: Int64) -> ExistingFileState {
        let fd = Darwin.openat(dirfd, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            return errno == ENOENT ? .missing : .unsafe
        }
        defer { _ = Darwin.close(fd) }

        var stBefore = stat()
        guard Darwin.fstat(fd, &stBefore) == 0,
              isOwnerPrivateRegularFile(stBefore),
              stBefore.st_size > 0,
              stBefore.st_size <= Int64(maxFileBytes)
        else { return .unsafe }

        var data = Data()
        data.reserveCapacity(min(Int(stBefore.st_size), maxFileBytes))
        var buf = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = Darwin.read(fd, &buf, buf.count)
            if n > 0 {
                if data.count + n > maxFileBytes { return .unsafe }
                data.append(buf, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .unsafe
            }
        }

        var stAfter = stat()
        guard Darwin.fstat(fd, &stAfter) == 0,
              isOwnerPrivateRegularFile(stAfter),
              stAfter.st_size == Int64(data.count),
              FileIdentity(stAfter) == FileIdentity(stBefore)
        else { return .unsafe }

        guard let store = StrictJSONParser.parseStore(data) else { return .unsafe }
        // Time anomaly defense: never mutate or drop rows if any recorded row lies in the future of `now`.
        guard store.rows.allSatisfy({ $0.at <= now }) else { return .unsafe }
        return .present(store, FileIdentity(stAfter), data)
    }


    /// An in-memory review can survive ordinary writes to the same store.
    /// Erasure, replacement and unsafe state revoke its old suggestions.
    /// Re-read only on a changed file, never at each poll. Return no row data.
    func reviewGeneration() -> SHA256.Digest? {
        guard let parts = Self.canonicalPathComponents(for: stateDir) else { return nil }
        let fd = Darwin.open(stateDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        guard Darwin.fstat(fd, &st) == 0, Self.isSafeStateDir(st),
              Self.verifyDirStillAtCanonicalPath(components: parts, expected: DirIdentity(st)),
              case .present(let store, let file, _) = Self.readExistingStore(in: fd, now: now),
              Self.verifyDirAndTargetUnchanged(dirfd: fd, components: parts,
                                               dirIdentity: DirIdentity(st), expectation: .present(file))
        else { return nil }
        return SHA256.hash(data: store.saltBytes)
    }

    private static func commitAtomic(
        data: Data,
        in dirfd: Int32,
        components: [String],
        dirIdentity: DirIdentity,
        expectation: TargetExpectation,
        permitted: () -> Bool
    ) -> Bool {
        let tokenKey = SymmetricKey(size: .bits128)
        let tokenHex = tokenKey.withUnsafeBytes { lowerHex($0, count: 16) }
        let tmpName = "\(tempPrefix)\(tokenHex)\(tempSuffix)"

        let tmpFD = Darwin.openat(
            dirfd,
            tmpName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard tmpFD >= 0 else { return false }

        var tmpClosed = false
        var committed = false
        defer {
            if !tmpClosed { _ = Darwin.close(tmpFD) }
            if !committed { _ = Darwin.unlinkat(dirfd, tmpName, 0) }
        }

        var tmpSt = stat()
        guard Darwin.fstat(tmpFD, &tmpSt) == 0,
              (tmpSt.st_mode & S_IFMT) == S_IFREG,
              tmpSt.st_nlink == 1,
              tmpSt.st_uid == Darwin.geteuid(),
              Darwin.fchmod(tmpFD, mode_t(0o600)) == 0
        else { return false }

        var writeOk = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(tmpFD, base.advanced(by: written), rawBuf.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOk = false
                    break
                }
            }
        }
        guard writeOk, Darwin.fsync(tmpFD) == 0 else { return false }
        var tmpStAfterSync = stat()
        guard Darwin.fstat(tmpFD, &tmpStAfterSync) == 0,
              isOwnerPrivateRegularFile(tmpStAfterSync),
              tmpStAfterSync.st_size == Int64(data.count)
        else { return false }
        let tmpIdentity = FileIdentity(tmpStAfterSync)
        let closeRC = Darwin.close(tmpFD)
        tmpClosed = true
        guard closeRC == 0 else { return false }

        // Final pause/revocation gate and TOCTOU check immediately before atomic replace.
        var preRenameTmpSt = stat()
        guard permitted(),
              verifyDirAndTargetUnchanged(
                dirfd: dirfd,
                components: components,
                dirIdentity: dirIdentity,
                expectation: expectation
              ),
              Darwin.fstatat(dirfd, tmpName, &preRenameTmpSt, AT_SYMLINK_NOFOLLOW) == 0,
              isOwnerPrivateRegularFile(preRenameTmpSt),
              FileIdentity(preRenameTmpSt) == tmpIdentity
        else { return false }

        switch expectation {
        case .missing:
            if Darwin.renameatx_np(dirfd, tmpName, dirfd, fileName, UInt32(RENAME_EXCL)) == 0 {
                committed = true
            } else if errno == ENOTSUP || errno == EINVAL {
                guard Darwin.linkat(dirfd, tmpName, dirfd, fileName, 0) == 0 else { return false }
                committed = true
                _ = Darwin.unlinkat(dirfd, tmpName, 0)
            } else {
                return false
            }
        case .present:
            guard Darwin.renameat(dirfd, tmpName, dirfd, fileName) == 0 else { return false }
            committed = true
        }

        _ = Darwin.fsync(dirfd)
        return true
    }

    private static func isStaleTempName(_ name: String) -> Bool {
        guard name.utf8.count == tempNameLength,
              name.hasPrefix(tempPrefix),
              name.hasSuffix(tempSuffix)
        else { return false }
        let middle = name.utf8.dropFirst(tempPrefix.utf8.count).dropLast(tempSuffix.utf8.count)
        return middle.count == 32 && middle.allSatisfy(isLowerHexByte)
    }

    private struct TempCandidate {
        let name: String
        let identity: FileIdentity
    }

    private static func listMatchingTempNames(in dirfd: Int32) -> [String]? {
        let dupFD = Darwin.dup(dirfd)
        guard dupFD >= 0 else { return nil }
        guard let dir = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return nil
        }
        defer { _ = Darwin.closedir(dir) }
        Darwin.rewinddir(dir)

        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if isStaleTempName(name) {
                names.append(name)
            }
        }
        names.sort()
        return names
    }

    /// Used by `forget`: returns every owned private regular stale temp file, or `nil` if the
    /// directory cannot be scanned or any entry matching our exact temp name is unsafe.
    private static func inspectOwnedStaleTempFiles(in dirfd: Int32) -> [TempCandidate]? {
        guard let names = listMatchingTempNames(in: dirfd) else { return nil }
        var owned: [TempCandidate] = []
        for name in names {
            var st = stat()
            guard Darwin.fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  isOwnedStaleTempFile(st)
            else { return nil }
            owned.append(TempCandidate(name: name, identity: FileIdentity(st)))
        }
        return owned
    }

    private static func verifyOwnedStaleTempFilesUnchanged(
        _ expected: [TempCandidate],
        in dirfd: Int32
    ) -> Bool {
        for temp in expected {
            var st = stat()
            guard Darwin.fstatat(dirfd, temp.name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  isOwnedStaleTempFile(st),
                  FileIdentity(st) == temp.identity
            else { return false }
        }
        return true
    }

    private static func cleanupStaleTempFiles(in dirfd: Int32) {
        guard let names = listMatchingTempNames(in: dirfd) else { return }
        var unlinkedAny = false
        for name in names {
            var st = stat()
            guard Darwin.fstatat(dirfd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  isOwnedStaleTempFile(st)
            else { continue }
            if Darwin.unlinkat(dirfd, name, 0) == 0 {
                unlinkedAny = true
            }
        }
        if unlinkedAny {
            _ = Darwin.fsync(dirfd)
        }
    }

    // MARK: - Strict RFC 8259 Schema Parser (Rejects Duplicate Keys, Floats, Extras, Trailing Bytes)

    private struct StrictJSONParser {
        private let bytes: [UInt8]
        private var idx: Int = 0

        static func parseStore(_ data: Data) -> Store? {
            var parser = StrictJSONParser(bytes: Array(data))
            return parser.parseRoot()
        }

        private mutating func skipWhitespace() {
            while idx < bytes.count {
                switch bytes[idx] {
                case 0x20, 0x09, 0x0A, 0x0D:
                    idx += 1
                default:
                    return
                }
            }
        }

        private mutating func consume(_ expected: UInt8) -> Bool {
            guard idx < bytes.count, bytes[idx] == expected else { return false }
            idx += 1
            return true
        }

        private mutating func parseRoot() -> Store? {
            skipWhitespace()
            guard consume(0x7B) else { return nil } // '{'
            skipWhitespace()
            guard idx < bytes.count, bytes[idx] != 0x7D else { return nil } // empty object missing required keys

            var version: Int64?
            var saltHex: String?
            var saltBytes: Data?
            var rows: [Row]?

            while true {
                skipWhitespace()
                guard let key = parseString() else { return nil }
                skipWhitespace()
                guard consume(0x3A) else { return nil } // ':'
                skipWhitespace()

                switch key {
                case "version":
                    guard version == nil, let v = parseStrictNonNegativeInt64(), v == Int64(SenderLinks.schemaVersion) else {
                        return nil
                    }
                    version = v
                case "salt":
                    guard saltHex == nil,
                          let hex = parseString(),
                          let decoded = Self.decodeExactLowerHex32(hex)
                    else { return nil }
                    saltHex = hex
                    saltBytes = decoded
                case "rows":
                    guard rows == nil, let parsedRows = parseRowsArray() else { return nil }
                    rows = parsedRows
                default:
                    return nil
                }

                skipWhitespace()
                if consume(0x2C) { // ','
                    continue
                }
                guard consume(0x7D) else { return nil } // '}'
                break
            }

            skipWhitespace()
            guard idx == bytes.count,
                  version != nil,
                  let saltHex,
                  let saltBytes,
                  let rows
            else { return nil }

            return Store(saltHex: saltHex, saltBytes: saltBytes, rows: rows)
        }

        private mutating func parseRowsArray() -> [Row]? {
            guard consume(0x5B) else { return nil } // '['
            skipWhitespace()
            if consume(0x5D) { return [] } // ']'

            var rows: [Row] = []
            var seenKeys: Set<String> = []
            while true {
                skipWhitespace()
                guard rows.count < SenderLinks.maxRows,
                      let row = parseRow(),
                      seenKeys.insert(row.key).inserted
                else { return nil }
                rows.append(row)

                skipWhitespace()
                if consume(0x2C) { // ','
                    continue
                }
                guard consume(0x5D) else { return nil } // ']'
                return rows
            }
        }

        private mutating func parseRow() -> Row? {
            guard consume(0x7B) else { return nil } // '{'
            skipWhitespace()
            guard idx < bytes.count, bytes[idx] != 0x7D else { return nil }

            var rowKey: String?
            var avatar: String?
            var at: Int64?

            while true {
                skipWhitespace()
                guard let field = parseString() else { return nil }
                skipWhitespace()
                guard consume(0x3A) else { return nil } // ':'
                skipWhitespace()

                switch field {
                case "key":
                    guard rowKey == nil,
                          let hex = parseString(),
                          Self.isExactLowerHex64(hex)
                    else { return nil }
                    rowKey = hex
                case "avatar":
                    guard avatar == nil,
                          let hex = parseString(),
                          Self.isExactLowerHex64(hex)
                    else { return nil }
                    avatar = hex
                case "at":
                    guard at == nil,
                          let ts = parseStrictNonNegativeInt64(),
                          SenderLinks.isValidTimestamp(ts)
                    else { return nil }
                    at = ts
                default:
                    return nil
                }

                skipWhitespace()
                if consume(0x2C) { // ','
                    continue
                }
                guard consume(0x7D) else { return nil } // '}'
                break
            }

            guard let rowKey, let avatar, let at else { return nil }
            return Row(key: rowKey, avatar: avatar, at: at)
        }

        private mutating func parseStrictNonNegativeInt64() -> Int64? {
            guard idx < bytes.count else { return nil }
            let first = bytes[idx]
            guard first >= 0x30, first <= 0x39 else { return nil }
            var value: Int64 = Int64(first - 0x30)
            idx += 1

            if first == 0x30 {
                if idx < bytes.count, bytes[idx] >= 0x30, bytes[idx] <= 0x39 {
                    return nil // leading zero
                }
            } else {
                while idx < bytes.count, bytes[idx] >= 0x30, bytes[idx] <= 0x39 {
                    let digit = Int64(bytes[idx] - 0x30)
                    let (mul, ov1) = value.multipliedReportingOverflow(by: 10)
                    let (add, ov2) = mul.addingReportingOverflow(digit)
                    guard !ov1, !ov2 else { return nil }
                    value = add
                    idx += 1
                }
            }

            if idx < bytes.count {
                let next = bytes[idx]
                if next == 0x2E || next == 0x65 || next == 0x45 { // '.', 'e', 'E'
                    return nil
                }
            }
            return value
        }

        private mutating func parseString() -> String? {
            guard consume(0x22) else { return nil } // '"'
            var out: [UInt8] = []
            while idx < bytes.count {
                let b = bytes[idx]
                idx += 1
                if b == 0x22 { // '"'
                    return String(bytes: out, encoding: .utf8)
                }
                if b < 0x20 {
                    return nil // unescaped control char
                }
                if b == 0x5C { // '\'
                    guard idx < bytes.count else { return nil }
                    let esc = bytes[idx]
                    idx += 1
                    switch esc {
                    case 0x22: out.append(0x22) // \"
                    case 0x5C: out.append(0x5C) // \\
                    case 0x2F: out.append(0x2F) // \/
                    case 0x62: out.append(0x08) // \b
                    case 0x66: out.append(0x0C) // \f
                    case 0x6E: out.append(0x0A) // \n
                    case 0x72: out.append(0x0D) // \r
                    case 0x74: out.append(0x09) // \t
                    case 0x75: // \uXXXX
                        guard let u1 = parseHex4() else { return nil }
                        let scalarValue: UInt32
                        if (0xD800...0xDBFF).contains(u1) {
                            guard idx + 2 <= bytes.count,
                                  bytes[idx] == 0x5C,
                                  bytes[idx + 1] == 0x75
                            else { return nil }
                            idx += 2
                            guard let u2 = parseHex4(), (0xDC00...0xDFFF).contains(u2) else { return nil }
                            scalarValue = 0x10000 + ((UInt32(u1) - 0xD800) << 10) + (UInt32(u2) - 0xDC00)
                        } else if (0xDC00...0xDFFF).contains(u1) {
                            return nil
                        } else {
                            scalarValue = UInt32(u1)
                        }
                        guard let scalar = UnicodeScalar(scalarValue) else { return nil }
                        out.append(contentsOf: String(scalar).utf8)
                    default:
                        return nil
                    }
                } else {
                    out.append(b)
                }
            }
            return nil
        }

        private mutating func parseHex4() -> UInt16? {
            guard idx + 4 <= bytes.count else { return nil }
            var value: UInt16 = 0
            for _ in 0..<4 {
                let b = bytes[idx]
                idx += 1
                let nibble: UInt16
                if b >= 0x30 && b <= 0x39 {
                    nibble = UInt16(b - 0x30)
                } else if b >= 0x61 && b <= 0x66 {
                    nibble = UInt16(b - 0x61 + 10)
                } else if b >= 0x41 && b <= 0x46 {
                    nibble = UInt16(b - 0x41 + 10)
                } else {
                    return nil
                }
                value = (value << 4) | nibble
            }
            return value
        }

        private static func isExactLowerHex64(_ s: String) -> Bool {
            s.utf8.count == 64 && s.utf8.allSatisfy(SenderLinks.isLowerHexByte)
        }

        private static func decodeExactLowerHex32(_ s: String) -> Data? {
            guard isExactLowerHex64(s) else { return nil }
            let utf8 = Array(s.utf8)
            var out = Data(capacity: 32)
            for i in stride(from: 0, to: 64, by: 2) {
                let hi = utf8[i] <= 0x39 ? utf8[i] - 0x30 : utf8[i] - 0x61 + 10
                let lo = utf8[i + 1] <= 0x39 ? utf8[i + 1] - 0x30 : utf8[i + 1] - 0x61 + 10
                out.append((hi << 4) | lo)
            }
            return out
        }
    }
}
