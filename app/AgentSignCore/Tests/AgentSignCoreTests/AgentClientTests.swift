#if !os(iOS)
import Foundation
import XCTest
@testable import AgentSignCore

/// The ssh-agent client against an agent that misbehaves.
final class AgentClientTests: XCTestCase {
    /// An agent that closes the connection at once gives an error. It must not end the process.
    func testAgentThatClosesTheSocket() throws {
        let path = "/tmp/ssca-\(UUID().uuidString.prefix(6)).sock"
        let fd = socket(AF_UNIX, 1, 0) // SOCK_STREAM
        defer { shutdown(fd, 2); close(fd); unlink(path) }
        var a = sockaddr_un()
        a.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &a.sun_path) { b in for (i, c) in path.utf8.enumerated() { b[i] = c } }
        let ok = withUnsafePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bindSocket(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0 && listen(fd, 8) == 0 }
        }
        XCTAssertTrue(ok)
        Thread.detachNewThread {
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                close(c)
            }
        }
        _ = signal(SIGPIPE, SIG_DFL)
        // More than a socket buffer, so the write is still in progress at the close.
        XCTAssertThrowsError(try AgentClient(socketPath: path).sign(key: Data("k".utf8), data: Data(count: 4 << 20)))
    }
}
#endif
