import CryptoKit
import Foundation
import XCTest
@testable import AgentSignCore

/// bind(2). In a class on a Mac, the plain name can mean the bindings method of NSObject.
func bindSocket(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ size: socklen_t) -> Int32 { bind(fd, address, size) }

/// A small HTTP/1.1 server on loopback for the tests of RelayClient. It checks the request
/// signature as a relay does, takes a pairing, and answers status and update calls.
final class FakeRelay: @unchecked Sendable {
    /// `version` is Agent-Sign-Version, when the signature covers it and the relay took the call.
    struct Call { var method, path: String; var version: String?; var body: Data; var connection: Int }

    enum Reply {
        case json(Int, String)
        /// With a signature for another path or none, and more headers.
        case raw(Int, String, signature: String?, headers: [String: String])
        /// Headers, then one byte in each interval.
        case trickle(TimeInterval)
        /// Headers without a length, then bytes without an end.
        case endless
        /// Nothing at all.
        case silent
        /// Closes the connection with no answer.
        case hangUp
    }

    let key = Curve25519.Signing.PrivateKey()
    let port: Int
    private let fd: Int32
    private let lock = NSLock()
    private var _calls: [Call] = []
    private var _handler: ((Call) -> Reply?)?
    private var _proxy: ((Data) -> Data)?
    private var _paired: Data?
    private var nonces = Set<String>()
    private var device: P256.Signing.PublicKey?

    init(device: P256.Signing.PublicKey?) throws {
        _ = signal(SIGPIPE, SIG_IGN)
        self.device = device
        fd = socket(AF_INET, 1, 0) // SOCK_STREAM
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET)
        a.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = fd
        let ok = withUnsafeMutablePointer(to: &a) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bindSocket(fd, $0, len) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        guard ok else { throw WireError("the fake relay cannot listen") }
        port = Int(UInt16(bigEndian: a.sin_port))
        Thread.detachNewThread { [weak self] in
            var n = 0
            while true {
                let c = accept(fd, nil, nil)
                guard c >= 0 else { return }
                n += 1
                let id = n
                Thread.detachNewThread { [weak self] in
                    while let self, self.serve(c, id) {}
                    close(c)
                }
            }
        }
    }

    func stop() { shutdown(fd, 2); close(fd) }

    var url: URL { URL(string: "http://127.0.0.1:\(port)")! }
    var relay: Relay { Relay(name: "vm", url: url, key: key.publicKey.rawRepresentation.base64URL) }
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
    /// What a proxy in front of the relay makes of each body.
    var proxy: ((Data) -> Data)? {
        get { lock.lock(); defer { lock.unlock() }; return _proxy }
        set { lock.lock(); _proxy = newValue; lock.unlock() }
    }
    /// The transport key of the last pairing that the relay took.
    var pairedKey: Data? { lock.lock(); defer { lock.unlock() }; return _paired }
    /// Answers in place of the relay's own answer when it returns one.
    var handler: ((Call) -> Reply?)? {
        get { lock.lock(); defer { lock.unlock() }; return _handler }
        set { lock.lock(); _handler = newValue; lock.unlock() }
    }

    func signature(_ path: String, _ body: String) -> String {
        try! key.signature(for: Data("agent-sign-relay-v1\n\(path)\n\(body)".utf8)).base64EncodedString()
    }

    /// Reads one call and answers it. False when the connection is done.
    private func serve(_ c: Int32, _ connection: Int) -> Bool {
        var buf = Data()
        let end = Data("\r\n\r\n".utf8)
        while buf.range(of: end) == nil { guard Self.more(c, &buf) else { return false } }
        let r = buf.range(of: end)!
        let lines = String(decoding: buf[..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var h: [String: String] = [:]
        for l in lines.dropFirst() {
            let p = l.split(separator: ":", maxSplits: 1)
            if p.count == 2 { h[p[0].lowercased()] = p[1].trimmingCharacters(in: .whitespaces) }
        }
        var body = Data(buf[r.upperBound...])
        while body.count < Int(h["content-length"] ?? "0")! { guard Self.more(c, &body) else { return false } }
        if let proxy { body = proxy(body) }
        let first = lines[0].split(separator: " ").map(String.init)
        let version = check(first[0], first[1], h, body)
        let call = Call(method: first[0], path: first[1], version: version, body: body, connection: connection)
        lock.lock()
        _calls.append(call)
        let handler = _handler
        lock.unlock()
        return write(handler?(call) ?? answer(call), to: c, path: call.path)
    }

    private static func more(_ c: Int32, _ buf: inout Data) -> Bool {
        var b = [UInt8](repeating: 0, count: 65536)
        let n = read(c, &b, b.count)
        guard n > 0 else { return false }
        buf.append(contentsOf: b[..<n])
        return true
    }

    /// The version that the call names, or nil when the relay refuses the call.
    private func check(_ method: String, _ path: String, _ h: [String: String], _ body: Data) -> String? {
        lock.lock(); defer { lock.unlock() }
        guard let time = h["agent-sign-time"], let nonce = h["agent-sign-nonce"], let version = h["agent-sign-version"],
              let sig = h["agent-sign-auth"].flatMap({ Data(base64Encoded: $0) }),
              let device, let s = try? P256.Signing.ECDSASignature(derRepresentation: sig) else { return nil }
        let text = "agent-sign-phone-v1\n\(relay.rk)\n\(method)\n\(path)\n\(time)\n\(nonce)\n\(version)\n\(Data(SHA256.hash(data: body)).hex)"
        guard device.isValidSignature(s, for: Data(text.utf8)), nonces.insert(nonce).inserted else { return nil }
        return version
    }

    private func answer(_ c: Call) -> Reply {
        if (c.method, c.path) == ("POST", "/v1/pair") { return pair(c.body) }
        guard c.version != nil else { return .json(401, #"{"error":"unauthorized"}"#) }
        switch (c.method, c.path) {
        case ("GET", "/v1/requests"): return .json(200, #"{"requests":[]}"#)
        case ("POST", "/v1/token"), ("POST", "/v1/presence"): return .json(200, #"{"ok":true}"#)
        case ("POST", "/v1/keys"):
            let sent = (try? JSONDecoder().decode([String: [String: String]].self, from: c.body))?["keys"] ?? [:]
            return .json(200, #"{"keys":["\#(sent.keys.sorted().joined(separator: #"",""#))"],"ok":true}"#)
        case ("GET", "/v1/status"): return .json(200, Self.status)
        case ("POST", "/v1/update"): return .json(200, #"{"update":{"mode":"on","state":"checking"}}"#)
        case ("DELETE", "/v1/device"):
            lock.lock(); device = nil; lock.unlock()
            return .json(200, #"{"ok":true}"#)
        default: return .json(404, #"{"error":"not found"}"#)
        }
    }

    static let commit = String(repeating: "0123456789", count: 4)
    static let status = #"""
        {"version":"1.4.0","commit":"\#(commit)","os":"linux","started":1800000000,"protocol":1,
         "update":{"mode":"on","state":"failed","target":"\#(commit)","error":"the build failed","checked":1800000100},
         "devices":[{"device":"iPhone","version":"1.3.0+\#(commit)","seen":1800000200},{"device":"mac-desk","version":"","seen":0}]}
        """#

    /// Takes any code. The answer names the body that came in, as the real relay does.
    private func pair(_ body: Data) -> Reply {
        struct Sent: Decodable { var transport_key: Data }
        guard let sent = try? JSONDecoder().decode(Sent.self, from: body),
              let key = try? P256.Signing.PublicKey(x963Representation: sent.transport_key) else { return .json(400, #"{"error":"bad body"}"#) }
        lock.lock()
        device = key
        _paired = sent.transport_key
        lock.unlock()
        return .json(200, #"{"relay":"vm","rk":"\#(relay.rk)","body_sha256":"\#(Data(SHA256.hash(data: body)).hex)","protocol":1}"#)
    }

    private func write(_ r: Reply, to c: Int32, path: String) -> Bool {
        func put(_ d: Data) -> Bool {
            var off = 0
            while off < d.count {
                let n = d.withUnsafeBytes { send(c, $0.baseAddress! + off, d.count - off, 0) }
                guard n > 0 else { return false }
                off += n
            }
            return true
        }
        func head(_ status: Int, _ h: [String: String]) -> Data {
            Data(("HTTP/1.1 \(status) X\r\n" + h.map { "\($0): \($1)\r\n" }.joined() + "\r\n").utf8)
        }
        switch r {
        case .json(let status, let body):
            return put(head(status, ["Content-Type": "application/json", "Content-Length": "\(body.utf8.count)", "Agent-Sign-Signature": signature(path, body)]) + Data(body.utf8))
        case .raw(let status, let body, let sig, var h):
            h["Content-Length"] = "\(body.utf8.count)"
            h["Agent-Sign-Signature"] = sig
            return put(head(status, h) + Data(body.utf8))
        case .trickle(let every):
            // The type is JSON, as from the relay. Without one, URLSession on a Mac waits for more
            // bytes to guess the type before it hands over the headers.
            guard put(head(200, ["Content-Type": "application/json", "Content-Length": "1000000"])) else { return false }
            while put(Data("x".utf8)) { Thread.sleep(forTimeInterval: every) }
            return false
        case .endless:
            guard put(head(200, ["Connection": "close"])) else { return false }
            let block = Data(repeating: 0x20, count: 1 << 16)
            // At full speed, Linux's URLSession delays the new calls of every session.
            while put(block) { Thread.sleep(forTimeInterval: 0.001) }
            return false
        case .silent:
            var b = Data()
            while Self.more(c, &b) {}
            return false
        case .hangUp: return false
        }
    }
}
