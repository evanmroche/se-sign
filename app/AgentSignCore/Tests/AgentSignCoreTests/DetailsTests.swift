import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// "Show details" off must never hide the caller, what is signed, or a row that warns.
final class DetailsTests: XCTestCase {
    func review(rows: [Review.Row], body: [String] = []) -> Review {
        Review(method: "yk-login", status: .approvable, kindLabel: "SSH LOGIN", icon: "", verb: "Log in",
               title: "root@host", rows: rows, body: body, unknownHostKey: nil, relayName: "r")
    }

    func testCompactViewKeepsCallerAndWarnings() {
        let v = review(rows: [
            .init("", "User", "root"),
            .init("", "Key", "yk-login"),
            .init("", "Session", "abc", .mono),
            .init("", "Extra", "plain"),
            .init("", "Host", "Unknown host key", .danger),
            .init("", "Service", "sftp", .warning),
            .init("", "Caller", "ssh < agent", .vmSays),
        ])
        let compact = v.visibleRows(showDetails: false).map(\.label)
        // "User" is essential, so it does not use up one of the two other rows.
        XCTAssertEqual(compact, ["User", "Key", "Session", "Host", "Service", "Caller"])
        XCTAssertTrue(v.hasDetails)
        XCTAssertEqual(v.visibleRows(showDetails: true).count, 7)
    }

    func testCompactViewKeepsAuthorAndShortensBody() {
        let v = review(rows: [.init("", "Tree", "a"), .init("", "Parent", "b"), .init("", "Date", "c"),
                              .init("", "Author", "Ada")],
                       body: ["1", "2", "3", "4"])
        XCTAssertEqual(v.visibleRows(showDetails: false).map(\.label), ["Tree", "Parent", "Author"])
        XCTAssertEqual(v.visibleBody(showDetails: false), ["1", "2", "+2 more lines"])
        XCTAssertEqual(v.visibleBody(showDetails: true).count, 4)
    }

    /// Essential rows stay even after two other plain rows; position does not matter.
    func testEssentialLabelsStayWherePositionWouldHideThem() {
        let v = review(rows: [.init("", "A", "1"), .init("", "B", "2"), .init("", "C", "3"),
                              .init("", "Tag", "v1"), .init("", "Object", "abc", .mono), .init("", "Merge", "2 parents")])
        XCTAssertEqual(v.visibleRows(showDetails: false).map(\.label), ["A", "B", "Tag", "Object", "Merge"])
    }

    func testFingerprintBreaksWithoutHyphens() {
        let fp = "SHA256:q3Zx8kP1mNw2vR7tYb5cL0dF4gH6jK9sA1eU3iO8pQ"
        let shown = Review.Row("", "Host key", fp, .danger).displayValue
        XCTAssertEqual(shown.replacingOccurrences(of: "\n", with: ""), fp)
        XCTAssertTrue(shown.split(separator: "\n").allSatisfy { $0.count <= 32 })
        XCTAssertEqual(Review.Row("", "User", fp).displayValue, fp)
        XCTAssertEqual(Review.Row("", "Session", "short", .mono).displayValue, "short")
    }

    func testNoDetailsToggleWhenNothingIsHidden() {
        let v = review(rows: [.init("", "User", "root"), .init("", "Caller", "x", .vmSays)], body: ["1"])
        XCTAssertFalse(v.hasDetails)
    }

    // MARK: Message body

    func testThreeLinesHideOne() {
        let v = review(rows: [], body: ["1", "2", "3"])
        XCTAssertEqual(v.visibleBody(showDetails: false), ["1", "2", "+1 more line"])
        XCTAssertTrue(v.hasDetails)
    }

    /// The check keeps 6 of 8 lines and adds "... 2 more lines". Compact hides 4 shown + 2 more.
    func testCheckMarkerAddsToHiddenCount() {
        let v = gitReview(message: "Subject\n\n" + (1...8).map { "line \($0)" }.joined(separator: "\n"))
        XCTAssertEqual(v.body.last, "... 2 more lines")
        XCTAssertEqual(v.visibleBody(showDetails: false), ["line 1", "line 2", "+6 more lines"])
        XCTAssertEqual(v.visibleBody(showDetails: true), v.body)
        XCTAssertTrue(v.hasDetails)
    }

    func testMarkerLookalikeInAShortBodyIsARealLine() {
        let v = review(rows: [], body: ["1", "2", "... 3 more lines"])
        XCTAssertEqual(v.visibleBody(showDetails: false), ["1", "2", "+1 more line"])
    }

    // MARK: Real reviews from the checks

    let core = CoreTests()

    func gitReview(headers: String = """
    tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904
    parent 96fd32cd826840a4db71b868354fdf02cadea3d8
    author Alex Doe <alex@example.com> 1797465600 -0800
    committer Alex Doe <alex@example.com> 1797465600 -0800
    """, message: String = "Add the relay\n\nIt serves the agent socket.", remote: String? = nil) -> Review {
        let payload = Data((headers + "\n\n" + message + "\n").utf8)
        let r = core.request(key: "git", data: core.sshsig(hash: Data(SHA512.hash(data: payload))),
                             publicKey: core.gitBlob, payload: payload, remote: remote)
        let v = Checks.review(r, relay: core.relay, context: core.context())
        XCTAssertEqual(v.status, .approvable)
        return v
    }

    /// Every essential, warning, and danger row, and every "VM says" row that is not a detail, is
    /// in the compact view, and details on shows every row.
    func assertKeepsWhatMatters(_ v: Review, mustShow: [String], file: StaticString = #filePath, line: UInt = #line) {
        let compact = v.visibleRows(showDetails: false)
        for r in v.rows where Review.essentialLabels.contains(r.label) || [.warning, .danger].contains(r.style)
            || (r.style == .vmSays && !Review.detailLabels.contains(r.label)) {
            XCTAssertTrue(compact.contains(r), "\(r.label) hidden", file: file, line: line)
        }
        for label in mustShow {
            XCTAssertTrue(compact.contains { $0.label == label }, "\(label) missing", file: file, line: line)
        }
        XCTAssertEqual(v.visibleRows(showDetails: true), v.rows, file: file, line: line)
    }

    func testSignedTagKeepsTagObjectAndTagger() {
        let v = gitReview(headers: """
        object 96fd32cd826840a4db71b868354fdf02cadea3d8
        type commit
        tag v1.0
        tagger Alex Doe <alex@example.com> 1797465600 -0800
        """, message: "Release 1.0")
        XCTAssertEqual(v.verb, "Sign tag")
        assertKeepsWhatMatters(v, mustShow: ["Tag", "Object", "Tagger", "Repo", "Caller"])
    }

    func testMergeCommitKeepsMergeAndAuthor() {
        let v = gitReview(headers: """
        tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904
        parent 96fd32cd826840a4db71b868354fdf02cadea3d8
        parent 1111111111111111111111111111111111111111
        author Alex Doe <alex@example.com> 1797465600 -0800
        committer Alex Doe <alex@example.com> 1797465600 -0800
        """, message: "Merge branch 'x'")
        assertKeepsWhatMatters(v, mustShow: ["Author", "Merge", "Repo", "Caller"])
    }

    func testCommitKeepsAuthorRepoAndCaller() {
        let v = gitReview()
        assertKeepsWhatMatters(v, mustShow: ["Author", "Repo", "Caller"])
        XCTAssertFalse(v.hasDetails)
    }

    func testCommitWithRemoteHidesOnlyTheFolder() {
        let v = gitReview(remote: "https://github.com/evanmroche/pve.git")
        assertKeepsWhatMatters(v, mustShow: ["Author", "Repo", "Caller"])
        XCTAssertEqual(v.visibleRows(showDetails: false).first { $0.label == "Repo" }?.value, "github.com/evanmroche/pve")
        XCTAssertEqual(v.rows.filter { !v.visibleRows(showDetails: false).contains($0) }.map(\.label), ["Folder"])
        XCTAssertTrue(v.hasDetails)
    }

    /// A detail label never hides a warning.
    func testDetailLabelNeverHidesAWarning() {
        let v = review(rows: [.init("", "Folder", "x", .warning), .init("", "Folder", "y", .vmSays)])
        XCTAssertEqual(v.visibleRows(showDetails: false).map(\.value), ["x"])
    }

    func testUnknownHostLoginKeepsHostRows() {
        let s = Data(repeating: 7, count: 32)
        let r = core.request(key: "login", data: core.userAuth(session: s), publicKey: core.loginBlob,
                             binds: [core.bind(session: s)])
        var v = Checks.review(r, relay: core.relay, context: core.context())
        XCTAssertEqual(v.status, .approvable)
        // The desk (macOS only) adds this row at index 2 for a host in known_hosts.
        v.rows.insert(.init("checkmark.circle", "ssh knows", "server"), at: min(2, v.rows.count))
        assertKeepsWhatMatters(v, mustShow: ["Host", "Host key", "ssh knows", "Caller"])
    }
}
