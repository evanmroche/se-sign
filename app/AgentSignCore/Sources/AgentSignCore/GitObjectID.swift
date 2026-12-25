import CryptoKit
import Foundation

/// The ID of a signed commit or tag (design: "The ID of the signed commit"). git puts the signature
/// into the object, so the ID exists only after the signature.
public enum GitObjectID {
    /// The ID of what a request asks to sign, with `signature` in it. Nil when it is no commit or tag.
    static func of(_ r: SignRequest, signature: Data) -> String? {
        guard let payload = r.payload.flatMap({ Data(base64Encoded: $0) }), let key = Data(base64Encoded: r.publicKey) else { return nil }
        return signed(payload: payload, publicKey: key, signature: signature)
    }

    /// `payload`: the commit or tag that was signed. `publicKey` and `signature`: SSH blobs, as in the
    /// Request and in the answer to it. Nil when git would not make an object from it.
    public static func signed(payload: Data, publicKey: Data, signature: Data) -> String? {
        // git reads the payload as a C string.
        guard let object = GitObject(payload), !payload.contains(0),
              let named = object.headers[object.isTag ? "object" : "tree"]?.first else { return nil }
        let sha256 = named.utf8.count == 64
        let armor = armor(publicKey: publicKey, signature: signature)
        var content = payload
        if object.isTag {
            content.append(armor)
        } else {
            // A header after the last one. Each line of its value after the first starts with a space.
            guard let end = payload.range(of: Data("\n\n".utf8)) else { return nil }
            var header = Data((sha256 ? "gpgsig-sha256" : "gpgsig").utf8)
            for line in armor.split(separator: UInt8(ascii: "\n")) { header += Data(" ".utf8) + line + Data("\n".utf8) }
            content.insert(contentsOf: header, at: end.lowerBound + 1)
        }
        let whole = Data("\(object.isTag ? "tag" : "commit") \(content.count)\0".utf8) + content
        return sha256 ? Data(SHA256.hash(data: whole)).hex : Data(Insecure.SHA1.hash(data: whole)).hex
    }

    /// The signature file that `ssh-keygen -Y sign` and `agent-sign-git` write (PROTOCOL.sshsig).
    static func armor(publicKey: Data, signature: Data) -> Data {
        var w = SSHWriter()
        w.raw(Data("SSHSIG".utf8))
        w.uint32(1)
        w.string(publicKey)
        w.string("git")
        w.string("")
        w.string("sha512")
        w.string(signature)
        var rest = Substring(w.data.base64EncodedString()), out = "-----BEGIN SSH SIGNATURE-----\n"
        while !rest.isEmpty {
            out += rest.prefix(70) + "\n"
            rest = rest.dropFirst(70)
        }
        return Data((out + "-----END SSH SIGNATURE-----\n").utf8)
    }
}
