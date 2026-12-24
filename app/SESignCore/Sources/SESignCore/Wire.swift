import Foundation

/// Errors from parsing SSH wire data. Every parse failure refuses the request.
public struct WireError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ d: String) { description = d }
}

/// Reads RFC 4251 types from a byte buffer. It never reads past the end.
public struct SSHReader {
    private let bytes: [UInt8]
    private(set) public var offset = 0

    public init(_ data: Data) { bytes = [UInt8](data) }

    public var remaining: Int { bytes.count - offset }
    public var atEnd: Bool { offset == bytes.count }

    public mutating func byte() throws -> UInt8 {
        guard remaining >= 1 else { throw WireError("short read: byte") }
        defer { offset += 1 }
        return bytes[offset]
    }

    public mutating func bool() throws -> Bool { try byte() != 0 }

    public mutating func uint32() throws -> UInt32 {
        guard remaining >= 4 else { throw WireError("short read: uint32") }
        let v = bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        offset += 4
        return v
    }

    public mutating func uint64() throws -> UInt64 {
        let high = UInt64(try uint32())
        return high << 32 | UInt64(try uint32())
    }

    public mutating func raw(_ n: Int) throws -> Data {
        guard n >= 0, remaining >= n else { throw WireError("short read: \(n) bytes") }
        defer { offset += n }
        return Data(bytes[offset..<offset + n])
    }

    public mutating func string() throws -> Data {
        let n = Int(try uint32())
        return try raw(n)
    }

    public mutating func text() throws -> String {
        guard let s = String(data: try string(), encoding: .utf8) else { throw WireError("string is not UTF-8") }
        return s
    }

    /// An mpint as unsigned big-endian bytes with no leading zeros. Negative values are refused.
    public mutating func mpint() throws -> Data {
        let d = [UInt8](try string())
        if let first = d.first, first & 0x80 != 0 { throw WireError("negative mpint") }
        return Data(d.drop(while: { $0 == 0 }))
    }
}

/// Writes RFC 4251 types.
public struct SSHWriter {
    public private(set) var data = Data()
    public init() {}

    public mutating func byte(_ b: UInt8) { data.append(b) }
    public mutating func bool(_ b: Bool) { data.append(b ? 1 : 0) }

    public mutating func uint32(_ v: UInt32) {
        data.append(contentsOf: [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
    }

    public mutating func uint64(_ v: UInt64) {
        uint32(UInt32(v >> 32))
        uint32(UInt32(v & 0xffff_ffff))
    }

    public mutating func raw(_ d: Data) { data.append(d) }

    public mutating func string(_ d: Data) {
        uint32(UInt32(d.count))
        data.append(d)
    }

    public mutating func string(_ s: String) { string(Data(s.utf8)) }

    /// Writes unsigned big-endian bytes as an mpint: no leading zeros, and a zero byte in front
    /// if the high bit is set.
    public mutating func mpint(_ unsigned: Data) {
        var d = Array([UInt8](unsigned).drop(while: { $0 == 0 }))
        if let first = d.first, first & 0x80 != 0 { d.insert(0, at: 0) }
        string(Data(d))
    }
}

public extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }

    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL s: String) {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        self.init(base64Encoded: t)
    }

    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var out = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}
