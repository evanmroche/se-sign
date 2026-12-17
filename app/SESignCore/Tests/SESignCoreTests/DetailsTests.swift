#if canImport(SwiftUI)
import XCTest
@testable import SESignCore

/// "Show details" off must never hide the caller or a row that warns.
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
        XCTAssertEqual(compact, ["User", "Key", "Host", "Service", "Caller"])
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
}
#endif
