import Foundation

/// What guards each signature with a Mac Secure Enclave key. It is fixed when the key is made.
public enum MacKeyProtection: String, Codable, Sendable {
    /// Touch ID, and only the fingers enrolled when the key was made.
    case touchID = "touch-id"
    /// The Mac's login password (or Touch ID, or an Apple Watch).
    case password

    public var text: String { self == .touchID ? "Touch ID" : "login password" }
}

/// The desk's rules for adding and deleting single keys (design: "Adding and deleting keys").
/// Pure Foundation, so the rules are tested on every platform. The macOS code that acts on them
/// is in Desk.swift (`DeskKeyManager`) and YubiKeyManager.swift.
public enum DeskKeyRules {
    public struct Refusal: Error, Equatable, CustomStringConvertible {
        /// For the command line.
        public let description: String
        /// For the window. nil: the same.
        public let words: Words?
        /// False: the same try again cannot work.
        public let canTryAgain: Bool

        public init(_ d: String, _ words: Words? = nil, canTryAgain: Bool = true) {
            description = d
            self.words = words
            self.canTryAgain = canTryAgain
        }
    }

    /// The kinds the owner can make as a Mac Secure Enclave key.
    public static let macKinds: [KeyKind] = [.login, .git]

    /// The name for a new Mac Secure Enclave key, or why not.
    public static func newMacKeyName(kind: KeyKind, label: String, existing: [String]) throws -> String {
        guard macKinds.contains(kind) else { throw Refusal("A Mac key can be SSH login or Git signing only.") }
        guard let name = KeyNames.make(kind: kind, label: label, prefix: KeyNames.macPrefix) else {
            throw Refusal("That label makes a name longer than \(KeyNames.maxLength) characters. Use a shorter label.")
        }
        guard !existing.contains(name) else { throw Refusal("A key named \(name) already exists. Use another label.") }
        return name
    }

    /// The protection for a new Mac key. `errorCode`: the LAError code from the Touch ID check.
    /// A key that the login password can use is weaker for its whole life, so the desk never
    /// picks that by itself: Touch ID can be out of use for a moment only (locked after failed
    /// tries, a closed lid), and macOS does not always say that a Mac has none.
    public static func macKeyProtection(touchIDUsable: Bool, errorCode: Int?, allowPassword: Bool) throws -> MacKeyProtection {
        if touchIDUsable { return .touchID }
        if allowPassword { return .password }
        throw Refusal(touchIDProblem(errorCode) + " No key was made. For a key that the login password guards instead, add --allow-password to agent-sign-desk pair or agent-sign-desk key new.",
                      Words(.notice, touchIDProblem(errorCode)))
    }

    /// Makes the first key of a YubiKey in Terminal. Agent Sign cannot do that: with no key in any slot,
    /// the ssh-agent cannot load the YubiKey, so nothing checks the PIN before the change.
    public static func firstKeyCommand(_ slot: KeyNames.YubiKeySlot) -> String {
        "ykman piv keys generate --algorithm ECCP256 --pin-policy ONCE --touch-policy ALWAYS \(slot.slot) yk.pem"
            + " && ykman piv certificates generate --subject \"\(certificateSubject(slot))\" \(slot.slot) yk.pem"
    }

    /// Why Touch ID cannot be used, and what to do. `errorCode`: as above.
    public static func touchIDProblem(_ errorCode: Int?) -> String {
        switch errorCode {
        case -8: // LAError.biometryLockout
            return "Touch ID is locked after failed tries. Lock the screen, unlock it with your password, then try again."
        case -7: // LAError.biometryNotEnrolled
            return "Touch ID has no finger set up. Add one in System Settings, then try again."
        default:
            return "Touch ID cannot be used now. Open the lid, or connect the keyboard with Touch ID, then try again."
        }
    }

    /// Why the owner cannot take `name` away from the desk, or nil when the owner can.
    /// `relaysPaired`: a relay needs at least one key from each device.
    public static func removalRefusal(name: String, existing: [String], relaysPaired: Bool) -> Refusal? {
        if KeyNames.reserved.contains(name) { return Refusal("\(name) is the transport key. It cannot be deleted.") }
        guard existing.contains(name) else { return Refusal("Agent Sign has no key named \(name).") }
        if relaysPaired && existing.count == 1 {
            return Refusal("\(name) is the last key, and a paired relay needs at least one. Unpair instead: agent-sign-desk forget <relay>, then sudo agent-sign unpair on the relay host.",
                           Words(.notice, "This is your last key, and your relays need at least one. Remove the relays first, or make another key."), canTryAgain: false)
        }
        return nil
    }

    /// The typed confirmation, as a refusal.
    public static func confirmationRefusal(typed: String, name: String) -> Refusal? {
        KeyNames.confirmationMatches(typed: typed, name: name) ? nil : Refusal("Type the key name \(name) exactly to confirm.")
    }

    /// What the owner can do with a key or a YubiKey slot.
    public enum Action: String, CaseIterable {
        case deleteMac, removeFromAgentSign, deleteFromYubiKey, addFromYubiKey, createOnYubiKey
    }

    /// The actions for a Mac Secure Enclave key in keys.json.
    public static func macActions() -> [Action] { [.deleteMac] }

    /// The actions for a YubiKey slot. `inKeys`: keys.json holds its name. `inAgent`: the agent
    /// shows a key for the slot. Delete from the YubiKey shows only while the setting is on.
    public static func yubiKeyActions(inKeys: Bool, inAgent: Bool, allowDelete: Bool) -> [Action] {
        if inKeys { return allowDelete ? [.removeFromAgentSign, .deleteFromYubiKey] : [.removeFromAgentSign] }
        if inAgent { return [.addFromYubiKey] }
        // Not in the agent: the slot may be empty. The create step checks that with ykman first.
        return [.createOnYubiKey]
    }

    /// A PIV PIN is 6 to 8 characters. A newline would end the line ykman and ssh-add read.
    public static func isPlausiblePIN(_ pin: String) -> Bool {
        (6...8).contains(pin.count) && !pin.contains(where: { $0.isNewline })
    }

    // MARK: ykman

    /// The only ykman commands the desk runs. Each one has an exact shape: a fixed subcommand
    /// path, then only the known flags with their fixed values, then one of the slots 9a, 9c, 9d,
    /// then the fixed file path or `-`. Any other token is refused: never `piv reset`, never
    /// another slot (`9e`, `card-auth`), never a PIN or management key in the arguments (`-P`,
    /// `--pin`, `-m`, `--management-key`).
    ///
    /// - `list --serials`: alone, with nothing else.
    /// - Every `piv` command starts with `--device <serial>`, so all the calls of one operation
    ///   go to the one YubiKey the desk checked.
    /// - The file of `piv keys generate` and `piv certificates generate` is a path from
    ///   `tempPEM()`.
    public static func ykmanArgsAllowed(_ args: [String]) -> Bool {
        if args == ["list", "--serials"] { return true }
        guard args.count >= 2, args[0] == "--device", isSerial(args[1]) else { return false }
        let rest = Array(args.dropFirst(2))
        // The file of the two commands that write one: the last token, and only a tempPEM() path.
        let file = rest.last.flatMap { isTempPEM($0) ? $0 : nil }
        return KeyNames.yubiKeySlots.contains { slot in
            let s = slot.slot
            var shapes: [[String]] = [
                ["piv", "keys", "info", s],
                ["piv", "keys", "export", s, "-"],
                ["piv", "keys", "delete", s],
                ["piv", "certificates", "export", s, "-"],
                ["piv", "certificates", "delete", s],
            ]
            if let file {
                shapes.append(["piv", "keys", "generate", "--algorithm", "ECCP256", "--pin-policy", "ONCE", "--touch-policy", "ALWAYS", s, file])
                shapes.append(["piv", "certificates", "generate", "--subject", certificateSubject(slot), s, file])
            }
            return shapes.contains(rest)
        }
    }

    /// The subject of the self-signed certificate the desk makes for a slot.
    public static func certificateSubject(_ slot: KeyNames.YubiKeySlot) -> String { "CN=Agent Sign \(slot.name)" }

    /// A new path for the public key file of one create: agent-sign-<UUID>.pem in the temporary folder.
    public static func tempPEM() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("agent-sign-\(UUID().uuidString).pem")
    }

    /// True only for a path that `tempPEM()` makes.
    public static func isTempPEM(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let name = url.lastPathComponent
        guard name.hasPrefix("agent-sign-"), name.hasSuffix(".pem") else { return false }
        let id = String(name.dropFirst("agent-sign-".count).dropLast(".pem".count))
        guard let uuid = UUID(uuidString: id), uuid.uuidString == id else { return false }
        return path == FileManager.default.temporaryDirectory.appendingPathComponent(name).path
    }

    /// A YubiKey serial number: 1 to 10 ASCII digits.
    public static func isSerial(_ s: String) -> Bool {
        (1...10).contains(s.count) && s.allSatisfy { ("0"..."9").contains($0) }
    }

    /// The one YubiKey to act on, from `ykman list --serials` and the number of Yubico USB
    /// devices plugged in. ykman leaves out a YubiKey whose serial it cannot read, so the USB
    /// count catches a second YubiKey that the list does not show.
    public static func singleSerial(list: (code: Int32, output: String), usbDevices: Int) throws -> String {
        guard list.code == 0 else {
            let last = lastLine(list.output)
            throw Refusal("Cannot list the YubiKeys: \(last.isEmpty ? "ykman exit \(list.code)" : last)", CardText.Keys.noSerial)
        }
        // Warnings can come on stderr, which shares the output: only lines of digits are serials.
        let serials = list.output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter(isSerial)
        guard usbDevices <= 1 else {
            throw Refusal("More than one YubiKey is plugged in (\(usbDevices) Yubico USB devices). Unplug all but the one with the key, then try again.", Words(.notice, CardText.Keys.twoYubiKeys))
        }
        guard serials.count <= 1 else {
            throw Refusal("More than one YubiKey is plugged in (serials \(serials.joined(separator: ", "))). Unplug all but the one with the key, then try again.",
                          Words(.notice, CardText.Keys.twoYubiKeys))
        }
        guard let s = serials.first else {
            throw Refusal("No YubiKey with a readable serial number is plugged in. Agent Sign acts only on a YubiKey it can name by serial.", CardText.Keys.noSerial)
        }
        return s
    }

    /// The text of the first PEM public key in `output` (ykman can add warnings around it).
    public static func pemPublicKey(in output: String) -> String? {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let b = lines.firstIndex(of: "-----BEGIN PUBLIC KEY-----"),
              let e = lines[b...].firstIndex(of: "-----END PUBLIC KEY-----") else { return nil }
        return lines[b...e].joined(separator: "\n") + "\n"
    }

    /// The uncompressed P-256 point in an OpenSSH `ecdsa-sha2-nistp256` public key blob, or nil.
    public static func p256Point(fromSSHBlob blob: Data) -> Data? {
        var fields: [Data] = []
        var i = blob.startIndex
        while i < blob.endIndex {
            guard blob.endIndex - i >= 4 else { return nil }
            let n = blob[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
            i += 4
            guard n >= 0, blob.endIndex - i >= n else { return nil }
            fields.append(Data(blob[i..<i + n]))
            i += n
        }
        guard fields.count == 3, fields[0] == Data("ecdsa-sha2-nistp256".utf8), fields[1] == Data("nistp256".utf8),
              fields[2].count == 65, fields[2].first == 0x04 else { return nil }
        return fields[2]
    }

    /// nil when `ykman piv keys export SLOT -` shows the same P-256 key as `expectedBlob` (the
    /// SSH blob in keys.json). Otherwise why the desk must not touch the slot.
    public static func slotKeyRefusal(export: (code: Int32, output: String), expectedBlob: Data, slot: String, serial: String) -> Refusal? {
        guard let want = p256Point(fromSSHBlob: expectedBlob) else {
            return Refusal("The key Agent Sign holds for slot \(slot) is not a P-256 key. Agent Sign does not delete it from the YubiKey.")
        }
        guard export.code == 0 else {
            let last = lastLine(export.output)
            return Refusal("Cannot read the public key in slot \(slot) of YubiKey \(serial): \(last.isEmpty ? "ykman exit \(export.code)" : last). Nothing changed.",
                           CardText.Keys.cannotReadSlot(slot))
        }
        guard let pem = pemPublicKey(in: export.output), let got = p256Point(fromPEM: pem) else {
            return Refusal("Slot \(slot) of YubiKey \(serial) does not hold a P-256 key. Nothing changed.", Words(.danger, CardText.Keys.wrongYubiKey(slot: slot)))
        }
        guard got == want else {
            return Refusal("Slot \(slot) of YubiKey \(serial) holds another key than the one Agent Sign holds. Is this the right YubiKey? Nothing changed.",
                           Words(.danger, CardText.Keys.wrongYubiKey(slot: slot)))
        }
        return nil
    }

    /// What a slot holds, from `ykman piv keys info SLOT` and `ykman piv certificates export SLOT -`.
    public enum SlotState: Equatable {
        case empty
        case occupied(String)
        /// A check failed for another reason. The desk then refuses to write to the slot.
        case unknown(String)
    }

    /// Empty only when both checks failed with the message for "nothing there". A check that
    /// succeeded means something is there; any other failure is unknown.
    public static func slotState(keyInfo: (code: Int32, output: String), certExport: (code: Int32, output: String)) -> SlotState {
        if keyInfo.code == 0 { return .occupied("the slot holds a key") }
        if certExport.code == 0 { return .occupied("the slot holds a certificate") }
        let k = keyInfo.output.lowercased(), c = certExport.output.lowercased()
        let noKey = k.contains("no key stored") || k.contains("no key in slot") || k.contains("no private key")
        let noCert = c.contains("no certificate") || c.contains("certificate not found")
        if noKey && noCert { return .empty }
        let why = (noKey ? certExport.output : keyInfo.output).trimmingCharacters(in: .whitespacesAndNewlines)
        return .unknown(why.isEmpty ? "ykman failed (\(noKey ? certExport.code : keyInfo.code))" : lastLine(why))
    }

    /// True when ykman wants a management key that is neither the default nor PIN-protected.
    public static func needsCustomManagementKey(_ output: String) -> Bool {
        let o = output.lowercased()
        return o.contains("management key") && (o.contains("enter") || o.contains("wrong") || o.contains("authenticat") || o.contains("abort"))
    }

    /// True when the YubiKey cannot delete a private key (firmware before 5.7).
    public static func keyDeleteUnsupported(_ output: String) -> Bool {
        let o = output.lowercased()
        return o.contains("5.7") || o.contains("not supported") || o.contains("unsupported") || o.contains("no such command")
    }

    /// The last line of ykman's output: the error itself.
    public static func lastLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
    }

    /// The uncompressed P-256 point (0x04 || X || Y) from a PEM public key (SubjectPublicKeyInfo),
    /// as `ykman piv keys generate` writes it. nil for anything else.
    public static func p256Point(fromPEM pem: String) -> Data? {
        let body = pem.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("-----") }.joined()
        guard pem.contains("BEGIN PUBLIC KEY"), let der = Data(base64Encoded: body) else { return nil }
        // SPKI for P-256: SEQ { SEQ { id-ecPublicKey, prime256v1 }, BIT STRING { 0x00, point } }.
        let prefix: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
                               0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00]
        guard der.count == prefix.count + 65, Array(der.prefix(prefix.count)) == prefix else { return nil }
        let point = der.suffix(65)
        guard point.first == 0x04 else { return nil }
        return Data(point)
    }

    // MARK: Relays

    /// Why the desk does not pair with the relay `name`, or nil. The name is the certificate
    /// principal, so a certificate for one of two relays with the same name would open the
    /// servers of the other. The iPhone has the same rule.
    public static func pairingRefusal(name: String, rk: String, paired: [Relay]) -> Refusal? {
        paired.first { $0.name == name && $0.rk != rk }.map {
            Refusal("A different relay named \($0.name) (rk \($0.rk)) is already paired. Forget it first if it was replaced: agent-sign-desk forget \($0.rk)")
        }
    }

    /// The paired relay that the owner means: by name, or by rk.
    public static func relay(_ nameOrRK: String, in paired: [Relay]) throws -> Relay {
        if let r = paired.first(where: { $0.rk == nameOrRK }) { return r }
        let named = paired.filter { $0.name == nameOrRK }
        guard named.count <= 1 else {
            throw Refusal("\(named.count) paired relays have the name \(nameOrRK). Use the rk instead: \(named.map(\.rk).joined(separator: ", "))")
        }
        guard let r = named.first else { throw Refusal("no paired relay named \(nameOrRK)") }
        return r
    }

    /// The key that a relay's 409 is about: "key name mac-git is held by another device" (the
    /// name) or "key mac-git is held by another device" (the key itself). nil for another text.
    static func heldKeyName(in error: String) -> String? {
        let end = " is held by another device"
        guard error.hasPrefix("key "), error.hasSuffix(end) else { return nil }
        return error.dropFirst("key ".count).dropLast(end.count).split(separator: " ").last.map(String.init)
    }

    // MARK: Relay sync

    /// One line for the owner after a sync: which relays took the new key set, and which did not.
    public static func syncSummary(synced: [String], failed: [String: String]) -> String {
        if synced.isEmpty && failed.isEmpty { return "No relays paired." }
        var parts: [String] = []
        if !synced.isEmpty { parts.append("Sent to \(synced.sorted().joined(separator: ", ")).") }
        if !failed.isEmpty {
            parts.append("Not sent to \(failed.keys.sorted().map { "\($0) (\(failed[$0] ?? ""))" }.joined(separator: ", ")). The desk tries again.")
        }
        return parts.joined(separator: " ")
    }
}

/// How a change of the keys ended, in the words of the window.
public struct KeyEnd: Equatable, Sendable {
    public enum Next: Equatable, Sendable {
        case nothing, tryAgain
        /// Touch ID cannot be used now. The owner can fix that, or take the login password.
        case password
    }

    /// `ok`: it worked. The words name the key.
    public var words: Words
    /// The new public key, for a copy.
    public var publicKey: String?
    public var next: Next

    public init(_ words: Words, publicKey: String? = nil, next: Next = .nothing) {
        self.words = words
        self.publicKey = publicKey
        self.next = next
    }

    /// `fact`: what did not happen, for example "The key was not made".
    public init(_ fact: String, failed error: Error, next: Next? = nil) {
        let r = error as? DeskKeyRules.Refusal
        let why = r?.words ?? Words(.danger, CutText(ShownText.oneLine("\(error)")).shown)
        self.init(Words(.danger, fact, why.oneText, command: why.command), next: next ?? (r?.canTryAgain == false ? .nothing : .tryAgain))
    }

    public var isGood: Bool { words.tone == .ok }
}

public extension Words {
    /// The fact and the sentence as one text.
    var oneText: String {
        guard let sentence else { return fact }
        return fact.last.map { ".:!?".contains($0) } == true ? "\(fact) \(sentence)" : "\(fact). \(sentence)"
    }
}
