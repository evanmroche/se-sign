import XCTest
@testable import AgentSignCore

final class VersionTextTests: XCTestCase {
    func testTheOrder() {
        for (a, b) in [("1.4.0", "1.4.1"), ("1.4.9", "1.4.10"), ("1.9.0+aa", "2.0.0+dev"), ("0.0.1", "0.1.0")] {
            XCTAssertTrue(VersionText.isOlder(a, than: b), a)
            XCTAssertFalse(VersionText.isOlder(b, than: a), a)
        }
        XCTAssertFalse(VersionText.isOlder("1.4.0+a", than: "1.4.0+b"), "one release")
        for odd in ["dev", "", "1.4", "1.4.0.1", "1..0", "-1.4.0", "1.4.x", "١.٤.٠", "0.0.0+dev"] {
            XCTAssertFalse(VersionText.isOlder(odd, than: "9.0.0"), odd)
            XCTAssertFalse(VersionText.isOlder("0.0.1", than: odd), odd)
        }
    }

    func testTheNewest() {
        func newest(_ v: String...) -> String? { VersionText.newest(v.map { RelayStatus(version: $0, commit: "") }) }
        XCTAssertEqual(newest("1.9.0+a", "1.10.0+b", "dev"), "1.10.0+b")
        XCTAssertNil(newest("dev", "0.0.0"))
        XCTAssertNil(newest())
    }

    func testWhatARelayDoes() {
        func text(_ u: RelayStatus.Update, _ version: String = "1.3.2") -> String {
            let s = RelayStatus(version: version, commit: "a", update: u)
            return VersionText.relay(s, newest: "1.4.0", others: [s, RelayStatus(version: "1.4.0", commit: "b")]).1
        }
        XCTAssertEqual(text(.init(mode: "on", state: "checking")), "Updating to 1.4.0: checking")
        XCTAssertEqual(text(.init(mode: "on", state: "checking"), "1.4.0"), "Up to date", "it looks for a release that nobody has")
        XCTAssertEqual(text(.init(mode: "on", state: "installing", target: "b")), "Updating to 1.4.0: installing")
        XCTAssertEqual(text(.init(mode: "on", state: "waiting", target: "b")), "Updating to 1.4.0: waits for a request to end")
        XCTAssertEqual(text(.init(mode: "off", state: "idle")), "Updates are off. Agent Sign Desk shows how to turn them on.")
        XCTAssertEqual(text(.init(mode: "off", state: "idle", error: "x")), "Behind. The newest release is 1.4.0.", "not known is not off")
        XCTAssertEqual(text(.init(mode: "on", state: "something new")), "Behind. The newest release is 1.4.0.")
        // The words of the relay never come into the text.
        XCTAssertFalse(text(.init(mode: "on", state: "failed", target: "b", error: "Tap here")).contains("Tap"))
    }

    /// The Mac makes its names with the same rule.
    func testANewKeyNameWithAPrefix() {
        XCTAssertEqual(KeyRules.newName(kind: .git, label: "Work", existing: ["mac-git"], prefix: KeyNames.macPrefix), .ok("mac-git-work"))
        XCTAssertEqual(KeyRules.newName(kind: .git, label: "", existing: ["mac-git"], prefix: KeyNames.macPrefix), .needsLabel("mac-git"))
        XCTAssertEqual(KeyRules.newName(kind: .git, label: "", existing: ["mac-git"]), .ok("git"))
        #if canImport(SwiftUI)
        XCTAssertFalse(KeyRules.NewName.needsLabel("git").isError, "the owner did not type one yet")
        XCTAssertNil(KeyRules.NewName.needsLabel("git").name, "so the button is off")
        XCTAssertTrue(KeyRules.NewName.exists("git-work").isError)
        #endif
    }
}
