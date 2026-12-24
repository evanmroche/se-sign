import Foundation

// STUB, for the merge only: the client team adds the real `RelayClient.removeDevice()` to
// RelayClient.swift. Delete this file then. The compiler reports a redeclaration until you do.
// It signs with the v1 text, as every other call does before that merge.
extension RelayClient {
    /// `DELETE /v1/device`: the relay removes the device that signs the call.
    public func removeDevice() async throws {
        let path = "/v1/device"
        guard var comps = URLComponents(url: relay.url, resolvingAgainstBaseURL: false) else { throw RelayError("bad relay URL") }
        comps.path = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + path
        guard let url = comps.url else { throw RelayError("bad relay URL") }
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        let time = Int(Date().timeIntervalSince1970), nonce = SSHCertificate.randomBytes(16).base64URL
        let sig = try signer.sign(Self.phoneAuthMessage(method: "DELETE", path: comps.path, time: time, nonce: nonce, body: Data()))
        req.setValue(String(time), forHTTPHeaderField: "SE-Sign-Time")
        req.setValue(nonce, forHTTPHeaderField: "SE-Sign-Nonce")
        req.setValue(sig.base64EncodedString(), forHTTPHeaderField: "SE-Sign-Auth")
        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        guard Self.verify(relayKey: relay.key, path: comps.path, body: data,
                          signature: http?.value(forHTTPHeaderField: "SE-Sign-Signature") ?? "") else {
            throw RelayError("\(relay.name) answered without a valid relay signature", status: http?.statusCode)
        }
        guard let status = http?.statusCode, (200..<300).contains(status) else {
            throw RelayError("HTTP \(http?.statusCode ?? 0)", status: http?.statusCode)
        }
    }
}
