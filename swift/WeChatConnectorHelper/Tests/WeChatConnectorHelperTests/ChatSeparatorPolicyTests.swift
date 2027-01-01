import XCTest
@testable import WeChatConnectorHelper

final class ChatSeparatorPolicyTests: XCTestCase {
    typealias Policy = ChatAmbientPolicy

    func testEmbeddedDotsKeepExactIdentityAndDoNotGrantAccess() throws {
        let names = ["WindMill", "Wind·Mill", "Wind•Mill", "Wind・Mill", "Wind-Mill", "Wind.Mill"]
        XCTAssertEqual(Set(names.map(Policy.canonicalSessionID)).count, names.count)
        XCTAssertEqual(Policy.displayTitle(" · Wind · Mill · (12) 🔕 · "), "Wind · Mill")
        XCTAssertEqual(Policy.canonicalSessionKey(for: "·· Wind · · · Mill · (12)"), "windmill")
        XCTAssertTrue(Policy.chatTitle("Wind·Mill (12) 🔕 ·").hasCount)
        for name in names {
            let sid = Policy.canonicalSessionID(for: name)
            let p = Policy(allowSessions: [sid])
            for other in names where other != name {
                let session = try XCTUnwrap(p.resolveSession(for: other, knownSessions: [(sid, name)]))
                XCTAssertNotEqual(session.sid, sid)
                XCTAssertFalse(p.isTitleAllowedForOCR(other, sid: session.sid))
                XCTAssertFalse(p.isTitleAllowedForNotif(other, sid: session.sid))
                XCTAssertEqual(p.resolvePrivacy(sessionID: session.sid, sessionName: other).tier, "local_only")
            }
        }
    }

    func testLookalikesOnlyNarrowAccessAndRespectAliases() {
        for name in ["Stone·Wood", "Stone•Wood", "Stone・Wood", "Stone‧Wood", "Stone⋅Wood", "Stone∙Wood"] {
            for alternate in ["StoneWood", "Stone•Wood", "Stone.Wood", "Stone-Wood"] {
                var p = Policy(allowSessions: ["linked"])
                let key = Policy.canonicalSessionKey(for: name)
                p.ambientExcludeTitles = [key]
                XCTAssertTrue(p.isTitleExcluded(alternate))
                p.ambientExcludeTitles = []
                p.workbenchExclusions = [Policy.canonicalSessionKey(for: alternate)]
                XCTAssertTrue(p.isTitleExcluded(name))
                p.workbenchExclusions = []
                p.sessionTiers = [name: "local_only"]
                XCTAssertEqual(p.resolvePrivacy(sessionID: "linked", sessionName: "Readable", observedTitle: alternate).tier, "local_only")
                p.sessionTiers = [alternate: "redacted"]
                XCTAssertEqual(p.resolvePrivacy(sessionID: "linked", sessionName: name).tier, "redacted")
            }
        }
        var policy = Policy(ambientExcludeTitles: ["stone-wood"])
        XCTAssertFalse(policy.isTitleExcluded("StoneWood"))
        XCTAssertFalse(policy.isTitleExcluded("Stone.Wood"))
        XCTAssertFalse(policy.isTitleExcluded("Stone·Wood Shop"))
        let oldID = Policy.canonicalSessionID(for: "StoneWood")
        policy.ambientExcludeTitles = [oldID]
        XCTAssertTrue(policy.isTitleExcluded("Stone·Wood"))
        policy.sessionAliases = [oldID: "former", "former": "archived"]
        policy.ambientExcludeTitles = ["archived"]
        XCTAssertTrue(policy.isTitleExcluded("Stone·Wood"))
        policy.ambientExcludeTitles = []
        XCTAssertEqual(policy.resolveSession(for: "Stone·Wood", knownSessions: [])?.sid,
                       Policy.canonicalSessionID(for: "Stone·Wood"))
        policy.allowSessions = ["Stone·Wood"]
        policy.sessionTiers = ["archived": "local_only"]
        XCTAssertEqual(policy.resolvePrivacy(sessionID: "fresh", sessionName: "Stone·Wood").tier, "local_only")
    }
}
