#if !os(iOS)
import Foundation
import XCTest
@testable import AgentSignCore

extension Process {
    /// Waits for the end by polling, from any thread. waitUntilExit() waits on the run loop of its
    /// thread, and after an `await` that is another thread, which can wait forever.
    func waitForEnd(_ timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(timeout)
        while isRunning && Date() < end { usleep(5000) }
        guard isRunning else { return }
        XCTFail("\(executableURL?.lastPathComponent ?? "a process") did not end", file: file, line: line)
        kill(processIdentifier, SIGKILL)
        while isRunning { usleep(5000) }
    }

    /// Stops a relay, and waits so that it writes nothing after the test removed its folder.
    func stop() {
        terminate()
        waitForEnd(10)
    }
}

/// A loopback port that is free now, below the range that macOS gives to outgoing connections.
func freePort() throws -> Int {
    for _ in 0..<100 {
        let port = Int.random(in: 20000..<32768) // Linux starts its range at 32768
        let fd = socket(AF_INET, 1, 0) // SOCK_STREAM
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = UInt16(port).bigEndian
        a.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let free = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bindSocket(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        if free { return port }
    }
    throw WireError("no free port")
}
#endif
