#if os(macOS)
import Foundation
import Darwin

/// A minimal ssh-agent client (draft-miller-ssh-agent): list keys and ask for a signature.
/// The desk signer uses it to sign with the YubiKey through the owner's own agent, so it never
/// holds a private key.
public struct AgentClient {
    public struct Identity: Equatable {
        public var blob: Data
        public var comment: String
    }

    public let socketPath: String
    /// How long to wait for the agent. A YubiKey waits for a touch, so this is generous.
    public var timeout: TimeInterval = 30

    public init(socketPath: String) { self.socketPath = socketPath }

    public func identities() throws -> [Identity] {
        let reply = try roundTrip(Data([11])) // SSH_AGENTC_REQUEST_IDENTITIES
        var r = SSHReader(reply)
        guard try r.byte() == 12 else { throw WireError("agent refused to list keys") } // IDENTITIES_ANSWER
        let n = Int(try r.uint32())
        guard n <= 64 else { throw WireError("too many agent keys") }
        var out: [Identity] = []
        for _ in 0..<n {
            out.append(Identity(blob: try r.string(), comment: (try? r.text()) ?? ""))
        }
        return out
    }

    /// Signs `data` with the key whose blob is `key`. Returns the SSH signature blob.
    public func sign(key: Data, data: Data, flags: UInt32 = 0) throws -> Data {
        var w = SSHWriter()
        w.byte(13) // SSH_AGENTC_SIGN_REQUEST
        w.string(key)
        w.string(data)
        w.uint32(flags)
        let reply = try roundTrip(w.data)
        var r = SSHReader(reply)
        let code = try r.byte()
        guard code == 14 else {
            var e = KeyError(code == 5 ? "The YubiKey did not sign (no touch, or refused)." : "agent error \(code)")
            e.trouble = code == 5 ? .noTouch : .agentFailed(e.description)
            throw e
        }
        return try r.string()
    }

    private func roundTrip(_ body: Data) throws -> Data {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw WireError("socket failed") }
        defer { close(fd) }
        // An agent that closes the socket before our write must give an error (EPIPE). The
        // default action of SIGPIPE ends the whole desk.
        _ = signal(SIGPIPE, SIG_IGN)
        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Array(socketPath.utf8)
        guard path.count < MemoryLayout.size(ofValue: addr.sun_path) else { throw WireError("socket path too long") }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in path.enumerated() { buf[i] = b }
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard ok == 0 else {
            var e = KeyError("cannot reach the ssh-agent at \(socketPath)")
            e.trouble = .agentUnreachable
            throw e
        }
        var frame = SSHWriter()
        frame.string(body)
        try writeAll(fd, frame.data)
        let lenBytes = try readExact(fd, 4)
        let len = lenBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard len > 0, len < 256 * 1024 else { throw WireError("bad agent reply length") }
        return try readExact(fd, Int(len))
    }

    private func writeAll(_ fd: Int32, _ d: Data) throws {
        var off = 0
        try d.withUnsafeBytes { buf in
            while off < d.count {
                let n = write(fd, buf.baseAddress! + off, d.count - off)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw WireError("agent write failed") }
                off += n
            }
        }
    }

    private func readExact(_ fd: Int32, _ count: Int) throws -> Data {
        var out = Data(count: count)
        var got = 0
        try out.withUnsafeMutableBytes { buf in
            while got < count {
                let n = read(fd, buf.baseAddress! + got, count - got)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw WireError(n == 0 ? "agent closed the connection" : "agent read timed out") }
                got += n
            }
        }
        return out
    }
}
#endif
