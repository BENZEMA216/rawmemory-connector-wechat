import Foundation
import XCTest
@testable import WeChatConnectorHelper

final class ConfigMigrationTests: XCTestCase {
    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wx-cfg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func write(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private func assertFailClosed(_ policy: ChatAmbientPolicy, _ message: String = "") {
        XCTAssertEqual(policy, ChatAmbientPolicy.failClosed(), message)
        XCTAssertFalse(policy.ambientOcrEnabled, message)
        XCTAssertFalse(policy.ocrCaptureAllLocalOnly, message)
        XCTAssertFalse(policy.ambientNotifEnabled, message)
        XCTAssertFalse(policy.notifCaptureAllLocalOnly, message)
        XCTAssertFalse(policy.captureMomentsEnabled, message)
        XCTAssertFalse(policy.captureArticlesEnabled, message)
        XCTAssertFalse(policy.articlesDefaultShareable, message)
        XCTAssertFalse(policy.captureFavoritesEnabled, message)
        XCTAssertFalse(policy.captureChannelsEnabled, message)
        XCTAssertFalse(policy.captureMiniProgramEnabled, message)
        XCTAssertTrue(policy.allowSessions.isEmpty, message)
        XCTAssertTrue(policy.ambientWatchTitles.isEmpty, message)
        XCTAssertEqual(policy.defaultAllowedTier, "local_only", message)
        XCTAssertFalse(policy.isTitleAllowedForOCR("Orchard Room"), message)
        XCTAssertFalse(policy.isTitleAllowedForNotif("Orchard Room"), message)
    }

    func testFreshInstallReturnsDefaultsWithoutWritingFiles() throws {
        let root = try makeTempRoot()
        let policy = ChatAmbientPolicy.load(from: root)
        XCTAssertEqual(policy, ChatAmbientPolicy())
        XCTAssertFalse(FileManager.default.fileExists(atPath: ChatAmbientPolicy.canonicalConfigURL(in: root).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ChatAmbientPolicy.legacyConfigURL(in: root).path))
    }

    func testWorkbenchExclusionAfterMigrationStopsBothInputsAndCanBeLifted() throws {
        let root = try makeTempRoot()
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: root)
        let cfg = #"{"notif_capture_all_local_only":true,"ocr_capture_all_local_only":true,"session_aliases":{"orchardroom":"archive"}}"#
        try write(cfg, to: legacy)
        let title = "Orchard Room"
        _ = ChatAmbientPolicy.load(from: root)
        for key in ["archive", title, ChatAmbientPolicy.canonicalSessionID(for: title)] {
            try write(#"{"exclude_sessions":["\#(key)"]}"#, to: legacy)
            let policy = ChatAmbientPolicy.load(from: root)
            for fromOCR in [true, false] {
                XCTAssertNil(policy.resolveSession(for: title, knownSessions: [], fromOCR: fromOCR))
                XCTAssertNotNil(policy.resolveSession(for: "Other Topic", knownSessions: [], fromOCR: fromOCR))
            }
        }
        try write(#"{"exclude_sessions":[]}"#, to: legacy)
        XCTAssertEqual(ChatAmbientPolicy.load(from: root).resolveSession(for: title, knownSessions: [])?.sid, "archive")
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), cfg)
        try write(#"{"exclude_sessions":123}"#, to: legacy)
        assertFailClosed(ChatAmbientPolicy.load(from: root), "ambiguous exclusions")
    }

    func testAmbientScopeSurvivesLatestHubSavingLegacyFieldNames() throws {
        let root = try makeTempRoot()
        try write(#"{"ocr_capture_all":true,"notif_capture_all":true}"#,
                  to: ChatAmbientPolicy.legacyConfigURL(in: root))
        for _ in 0..<2 {
            let config = ChatAmbientPolicy.load(from: root)
            XCTAssertTrue(config.isTitleAllowedForOCR("Test Hall"))
            XCTAssertTrue(config.isTitleAllowedForNotif("Test Hall"))
        }
    }

    func testCanonicalPathIsLoadedAndPreferredOverLegacy() throws {
        let root = try makeTempRoot()
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: root)
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)

        let canonicalJSON = #"{"ambient_ocr_enabled":true,"ocr_capture_all_local_only":false,"ambient_watch_titles":["Canonical Room"],"allow_sessions":["wx_amb_canon"],"default_allowed_tier":"redacted","session_tiers":{"wx_amb_canon":"shareable"},"project_map":{"wx_amb_canon":"proj-a"}}"#
        let legacyJSON = #"{"ambient_ocr_enabled":false,"ocr_capture_all_local_only":true,"ambient_watch_titles":["Legacy Room"],"allow_sessions":["wx_amb_legacy"]}"#
        try write(canonicalJSON, to: canonical)
        try write(legacyJSON, to: legacy)

        let policy = ChatAmbientPolicy.load(from: root)
        XCTAssertTrue(policy.ambientOcrEnabled)
        XCTAssertFalse(policy.ocrCaptureAllLocalOnly)
        XCTAssertEqual(policy.allowSessions, ["wx_amb_canon"])
        XCTAssertEqual(policy.rawWatchTitles, ["Canonical Room"])
        XCTAssertTrue(policy.isTitleAllowedForOCR("Canonical Room"))
        XCTAssertFalse(policy.isTitleAllowedForOCR("Legacy Room"))
        XCTAssertEqual(policy.defaultAllowedTier, "redacted")
        XCTAssertEqual(policy.resolvePrivacy(sessionID: "wx_amb_canon", sessionName: "Canonical Room").tier, "shareable")
        XCTAssertEqual(policy.resolvePrivacy(sessionID: "wx_amb_canon", sessionName: "Canonical Room").project, "proj-a")
        // Verify neither file was clobbered.
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), canonicalJSON)
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), legacyJSON)
    }

    func testLinkedSessionCannotDropOriginalTitleRestrictionOrInheritAGrant() throws {
        let root = try makeTempRoot()
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)
        try write("""
        {
            "allow_sessions": ["archive"],
            "session_aliases": {"orchardroom": "archive"},
            "session_display_names": {"archive": "Renamed"},
            "session_tiers": {"archive": "shareable", "Orchard Room": "local_only"}
        }
        """, to: legacy)
        let title = "ORCHARD ROOM"
        for _ in 0..<2 { // Check the migrated configuration and its reload.
            var policy = ChatAmbientPolicy.load(from: root)
            let session = try XCTUnwrap(policy.resolveSession(for: title, knownSessions: []))
            XCTAssertEqual(session.sid, "archive")
            XCTAssertEqual(session.policyName, "Renamed")
            func tier() -> String {
                policy.resolvePrivacy(sessionID: session.sid, sessionName: session.policyName,
                                      observedTitle: title).tier
            }
            XCTAssertEqual(tier(), "local_only")
            policy.sessionTiers["Orchard Room"] = "redacted"
            XCTAssertEqual(tier(), "redacted")
            policy.sessionTiers["Orchard Room"] = "shareable"
            XCTAssertEqual(tier(), "shareable")
            policy.allowSessions.removeAll()
            XCTAssertEqual(tier(), "local_only")
        }
    }

    func testLegacyConfigMigratesAtomicallyWithoutRemovingLegacy() throws {
        let root = try makeTempRoot()
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: root)
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)
        let legacyJSON = #"{"ambient_ocr_enabled":true,"ambient_notif_enabled":false,"ambient_watch_titles":["Orchard Room"],"ambient_exclude_titles":["Muted Room"],"allow_sessions":["wx_amb_111111111111"],"session_tiers":{"wx_amb_111111111111":"redacted"},"session_aliases":{"wx_amb_old":"wx_amb_111111111111"},"session_display_names":{"wx_amb_111111111111":"Orchard"},"watch_dirs":["~/Exports"]}"#
        try write(legacyJSON, to: legacy)

        let policy = ChatAmbientPolicy.load(from: root)
        XCTAssertTrue(policy.ambientOcrEnabled)
        XCTAssertFalse(policy.ambientNotifEnabled)
        XCTAssertEqual(policy.allowSessions, ["wx_amb_111111111111"])
        XCTAssertTrue(policy.isTitleAllowedForOCR("Orchard Room"))
        XCTAssertTrue(policy.isTitleExcluded("Muted Room"))

        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: canonical.path))
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), legacyJSON)
        // Legacy file remains untouched.
        XCTAssertTrue(fm.fileExists(atPath: legacy.path))
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), legacyJSON)
        // Check permissions (0600 file in 0700 dir) and no stray temp files.
        let fileAttrs = try fm.attributesOfItem(atPath: canonical.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let dirAttrs = try fm.attributesOfItem(atPath: canonical.deletingLastPathComponent().path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        let entries = try fm.contentsOfDirectory(atPath: canonical.deletingLastPathComponent().path)
        XCTAssertEqual(entries, ["rawmemory-connector-wechat.json"])

        // Editing legacy later must not override migrated canonical file.
        try write(#"{"allow_sessions":["wx_amb_override"]}"#, to: legacy)
        let reloaded = ChatAmbientPolicy.load(from: root)
        XCTAssertEqual(reloaded.allowSessions, ["wx_amb_111111111111"])
    }

    func testMalformedAndNonListAllowlistFailClosedWithoutMigrating() throws {
        let invalidPayloads = [
            "{",
            "[]",
            #""string""#,
            "123",
            "null",
            #"{"allow_sessions":"wx_amb_1"}"#,
            #"{"allow_sessions":42}"#,
            #"{"allow_sessions":true}"#,
            #"{"allow_sessions":null}"#,
            #"{"allow_sessions":{"wx_amb_1":true}}"#,
            #"{"allow_sessions":[1,2]}"#,
            #"{"allow_sessions":["wx_amb_1",2]}"#,
            #"{"allow_sessions":[true]}"#,
            #"{"ambient_watch_titles":"Orchard Room"}"#,
            #"{"ambient_exclude_titles":"Bad"}"#,
            #"{"self_names":123}"#,
            #"{"watch_dirs":"/tmp/exports"}"#,
            #"{"ambient_ocr_enabled":1}"#,
            #"{"ocr_capture_all_local_only":"true"}"#,
            #"{"default_allowed_tier":"public"}"#,
            #"{"default_allowed_tier":true}"#,
            #"{"session_tiers":{"a":"invalid"}}"#,
            #"{"session_tiers":{"a":false}}"#,
            #"{"project_map":["not-a-dict"]}"#,
            #"{"session_aliases":{"a":123}}"#,
        ]
        for payload in invalidPayloads {
            // Malformed legacy must fail closed AND never create canonical.
            let legacyRoot = try makeTempRoot()
            try write(payload, to: ChatAmbientPolicy.legacyConfigURL(in: legacyRoot))
            assertFailClosed(ChatAmbientPolicy.load(from: legacyRoot), "legacy: \(payload)")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: ChatAmbientPolicy.canonicalConfigURL(in: legacyRoot).path),
                "malformed legacy must not create canonical: \(payload)"
            )

            // Malformed canonical must fail closed.
            let canonRoot = try makeTempRoot()
            try write(payload, to: ChatAmbientPolicy.canonicalConfigURL(in: canonRoot))
            assertFailClosed(ChatAmbientPolicy.load(from: canonRoot), "canonical: \(payload)")
        }
    }

    func testCorruptCanonicalDoesNotFallBackToValidLegacyOrOverwrite() throws {
        let root = try makeTempRoot()
        let canonical = ChatAmbientPolicy.canonicalConfigURL(in: root)
        let legacy = ChatAmbientPolicy.legacyConfigURL(in: root)
        try write(#"{"allow_sessions":"not-a-list"}"#, to: canonical)
        try write(#"{"allow_sessions":["wx_amb_legacy"],"ocr_capture_all_local_only":true}"#, to: legacy)

        assertFailClosed(ChatAmbientPolicy.load(from: root), "corrupt canonical must not fall back to legacy")
        XCTAssertEqual(try String(contentsOf: canonical, encoding: .utf8), #"{"allow_sessions":"not-a-list"}"#)
    }

    func testSymlinksAndOversizedFilesFailClosedWithoutMigration() throws {
        let fm = FileManager.default
        let outsideRoot = try makeTempRoot()
        let outsideFile = outsideRoot.appendingPathComponent("secret.json")
        try write(#"{"allow_sessions":["wx_amb_secret"]}"#, to: outsideFile)

        // 1. Symlinked canonical file
        let r1 = try makeTempRoot()
        let canon1 = ChatAmbientPolicy.canonicalConfigURL(in: r1)
        try fm.createDirectory(at: canon1.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: canon1, withDestinationURL: outsideFile)
        assertFailClosed(ChatAmbientPolicy.load(from: r1), "symlinked canonical file")

        // 2. Symlinked plugin_configs dir with valid legacy file -> fails closed, writes nothing outside
        let r2 = try makeTempRoot()
        let outsideDir = outsideRoot.appendingPathComponent("outside_configs")
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: r2.appendingPathComponent("plugin_configs"), withDestinationURL: outsideDir)
        try write(#"{"allow_sessions":["wx_amb_ok"]}"#, to: ChatAmbientPolicy.legacyConfigURL(in: r2))
        assertFailClosed(ChatAmbientPolicy.load(from: r2), "symlinked plugin_configs dir")
        XCTAssertTrue((try fm.contentsOfDirectory(atPath: outsideDir.path)).isEmpty)

        // 3. Symlinked legacy file
        let r3 = try makeTempRoot()
        let legacy3 = ChatAmbientPolicy.legacyConfigURL(in: r3)
        try fm.createDirectory(at: legacy3.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: legacy3, withDestinationURL: outsideFile)
        assertFailClosed(ChatAmbientPolicy.load(from: r3), "symlinked legacy file")
        XCTAssertFalse(fm.fileExists(atPath: ChatAmbientPolicy.canonicalConfigURL(in: r3).path))

        // 4. Symlinked legacy parent directory
        let r4 = try makeTempRoot()
        let outsideChatDir = outsideRoot.appendingPathComponent("outside_chat")
        try write(#"{"allow_sessions":["wx_amb_ok"]}"#, to: outsideChatDir.appendingPathComponent("chat_allowlist.json"))
        try fm.createDirectory(at: r4.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: r4.appendingPathComponent("inbox/chat"), withDestinationURL: outsideChatDir)
        assertFailClosed(ChatAmbientPolicy.load(from: r4), "symlinked legacy parent dir")
        XCTAssertFalse(fm.fileExists(atPath: ChatAmbientPolicy.canonicalConfigURL(in: r4).path))

        // 5. Oversized canonical file (> 4 MiB)
        let r5 = try makeTempRoot()
        let canon5 = ChatAmbientPolicy.canonicalConfigURL(in: r5)
        try fm.createDirectory(at: canon5.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x20, count: 4 * 1024 * 1024 + 1).write(to: canon5)
        assertFailClosed(ChatAmbientPolicy.load(from: r5), "oversized canonical file")
    }
}
