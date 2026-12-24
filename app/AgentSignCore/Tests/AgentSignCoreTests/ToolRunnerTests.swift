#if os(macOS)
import Foundation
import XCTest
@testable import AgentSignCore

final class ToolRunnerTests: XCTestCase {
    private var dir = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-runner-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func sh(_ script: String, stdin: Data = Data(), timeout: TimeInterval = 20, termGrace: TimeInterval = 0,
                    stderr: Bool = true, limit: Int = ToolRunner.outputLimit) -> ToolRunner.Result {
        ToolRunner.run("/bin/sh", ["-c", script], env: ["PATH": "/usr/bin:/bin"], cwd: dir.path, stdin: stdin,
                       timeout: timeout, termGrace: termGrace, stderr: stderr, limit: limit)
    }
    private func text(_ r: ToolRunner.Result) -> String { String(decoding: r.output, as: UTF8.self) }
    private func pid(_ name: String) throws -> pid_t {
        let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
        return try XCTUnwrap(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
    /// A killed process stays for a moment, until its new parent reaps it.
    private func isGone(_ pid: pid_t) -> Bool {
        for _ in 0..<100 {
            if kill(pid, 0) != 0 { return true }
            usleep(20_000)
        }
        return false
    }

    func testResult() {
        XCTAssertEqual(sh("exit 3").code, 3)
        let killed = sh("kill -KILL $$")
        XCTAssertEqual(killed.signal, SIGKILL)
        XCTAssertEqual(killed.code, 128 + SIGKILL)
        XCTAssertEqual(text(sh("echo a; echo b >&2")), "a\nb\n")
        XCTAssertEqual(text(sh("echo a; echo b >&2", stderr: false)), "a\n")
        XCTAssertEqual(text(sh("cat; echo end")), "end\n", "no input")
        XCTAssertEqual(text(sh("cat", stdin: Data("123456\n".utf8))), "123456\n")
        XCTAssertNotNil(ToolRunner.run("/no/such", [], env: [:], timeout: 5).startError)
        let cut = sh("printf 123456", limit: 4)
        XCTAssertEqual(text(cut), "3456")
        XCTAssertTrue(cut.isCut)
    }

    /// The output ends before the tool does.
    func testWaitsForAToolThatClosedItsOutput() {
        XCTAssertEqual(sh("exec >&- 2>&-; sleep 0.3; exit 4").code, 4)
        XCTAssertTrue(sh("exec >&- 2>&-; exec sleep 30", timeout: 0.3).timedOut)
    }

    func testATimeoutLetsTheToolCleanUp() {
        let r = sh("trap 'echo cleaned; exit 1' TERM; echo ready; while :; do sleep 0.1; done", timeout: 0.5, termGrace: 10, stderr: false)
        XCTAssertTrue(r.timedOut)
        XCTAssertEqual(text(r), "ready\ncleaned\n")
    }

    /// When the call returns, no process of the group is left to kill later: by then, its group ID
    /// could belong to another process.
    func testATimeoutLeavesNoProcess() throws {
        let start = Date()
        let r = sh("(trap '' TERM; exec sleep 30) & echo $! > child; wait", timeout: 0.5, termGrace: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
        XCTAssertTrue(isGone(try pid("child")))
    }

    /// The tool ended well, but its child holds the output open.
    func testAChildThatHoldsTheOutputDoesNotBlock() throws {
        let start = Date()
        let r = sh("sleep 30 & echo $! > child; echo done", timeout: 25)
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        XCTAssertFalse(r.timedOut)
        XCTAssertEqual(r.code, 0)
        XCTAssertEqual(text(r), "done\n")
        XCTAssertTrue(isGone(try pid("child")))
    }
}
#endif
