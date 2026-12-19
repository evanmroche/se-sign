#if os(macOS)
import CryptoKit
import Foundation
import IOKit
import LocalAuthentication
import Security

/// The desk signer (design: "Several signer devices"): the Mac fetches requests for its own keys,
/// runs the same checks as the phone, asks the owner in a dialog, and signs with the YubiKey
/// through the owner's ssh-agent.

/// Asks the owner. Returns true only for an explicit Approve.
public protocol DeskApprover {
    func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> Bool
    /// Tells the owner about a refused request. No choice is offered.
    func tellRefused(_ review: Review, reason: String)
    /// Closes the card that ask shows, as if it timed out: the request was answered on another
    /// device. Called from any thread.
    func dismiss()
    /// Sets what the next card's "Trust as" calls: pin the unknown host key under a name and
    /// return the review checked again. nil: no trust offered.
    func offerTrust(_ handler: ((String) -> Review?)?)
    /// Shows the request with a YubiKey PIN field: the YubiKey is plugged in but not loaded in
    /// the ssh-agent, or it forgot its PIN. Returns the PIN on Approve, nil on Deny or timeout.
    /// `note` says why, or what went wrong on the last try.
    func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> String?
    /// The time picked on the last card that ask or askPIN showed, for methods that offer one.
    /// nil: the method's first time.
    func pickedDuration() -> Int?
}

public extension DeskApprover {
    func dismiss() {}
    func offerTrust(_ handler: ((String) -> Review?)?) {}
    func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> String? { nil }
    func pickedDuration() -> Int? { nil }
}

/// Loads the YubiKey into the macOS ssh-agent with the steps of yk-load
/// (https://github.com/evanmroche/yk-load): `ssh-add -e`, then `ssh-add -s <PKCS#11 library>`.
/// The PIN goes to ssh-add's askpass helper through a pipe, never through arguments, the
/// environment, or a file. The helper is se-sign-desk itself, run with SESIGN_ASKPASS=1.
public enum YubiKeyLoader {
    /// The PKCS#11 library. The macOS ssh-agent refuses one under /opt/homebrew, so the default is
    /// the copy in /usr/local/lib. $SESIGN_PKCS11 overrides it.
    public static var provider: String {
        ProcessInfo.processInfo.environment["SESIGN_PKCS11"] ?? "/usr/local/lib/libykcs11.dylib"
    }
    /// The askpass helper: this program, unless a test sets another.
    public static var askpass: String = Bundle.main.executablePath ?? CommandLine.arguments[0]
    /// ssh-add, for tests.
    public static var sshAdd = "/usr/bin/ssh-add"
    /// At most this many PIN tries per request. A YubiKey locks its PIN after 3 wrong ones.
    public static let maxTries = 2

    /// True when a Yubico USB device (vendor 0x1050) is plugged in.
    public static func isPluggedIn() -> Bool { pluggedInCount() > 0 }

    /// The number of Yubico USB devices (vendor 0x1050) plugged in.
    public static func pluggedInCount() -> Int {
        guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return 0 }
        // idVendor is not a key IOUSBHostDevice matches on directly: it must go in IOPropertyMatch.
        match[kIOPropertyMatchKey] = ["idVendor": 0x1050]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return 0 }
        defer { IOObjectRelease(it) }
        var n = 0
        var dev = IOIteratorNext(it)
        while dev != 0 {
            IOObjectRelease(dev)
            n += 1
            dev = IOIteratorNext(it)
        }
        return n
    }

    /// Removes the provider, then adds it again with the PIN. Returns nil on success, or why not.
    public static func load(pin: String, agentSocket: String) -> String? {
        guard FileManager.default.fileExists(atPath: provider) else { return "no PKCS#11 library at \(provider)" }
        var env = ProcessInfo.processInfo.environment
        env["SSH_AUTH_SOCK"] = agentSocket
        _ = run([ "-e", provider], env: env, stdin: nil)
        env["SSH_ASKPASS"] = askpass
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["DISPLAY"] = env["DISPLAY"] ?? ":0"
        env["SESIGN_ASKPASS"] = "1"
        let (code, err) = run(["-s", provider], env: env, stdin: Data((pin + "\n").utf8))
        if code == 0 { return nil }
        let msg = err.trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.isEmpty ? "ssh-add failed (\(code))" : msg
    }

    private static func run(_ args: [String], env: [String: String], stdin: Data?) -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: sshAdd)
        p.arguments = args
        p.environment = env
        let inPipe = Pipe(), errPipe = Pipe()
        p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = errPipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return (-1, "\(error)") }
        if let stdin {
            inPipe.fileHandleForWriting.write(stdin)
            try? inPipe.fileHandleForWriting.close()
        }
        let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if done.wait(timeout: .now() + 60) == .timedOut { p.terminate(); return (-1, "ssh-add timed out") }
        return (p.terminationStatus, err)
    }
}

/// Host names from the Mac's own known_hosts files, by host key fingerprint. ssh checked the
/// host key against these before it asked to log in, so they name the host the owner meant.
public enum KnownHosts {
    public static var files: [String] = [NSHomeDirectory() + "/.ssh/known_hosts", "/etc/ssh/ssh_known_hosts"]

    /// Every name a known_hosts line gives this fingerprint, names before addresses. Hashed
    /// entries, @revoked, and @cert-authority lines are skipped.
    public static func names(for fingerprint: String) -> [String] {
        var out: [String] = []
        for f in files {
            guard let text = try? String(contentsOfFile: f, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n") {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 3, !parts[0].hasPrefix("#"), !parts[0].hasPrefix("@"), !parts[0].hasPrefix("|"),
                      let blob = Data(base64Encoded: String(parts[2])),
                      let key = try? SSHPublicKey(blob: blob), key.fingerprint == fingerprint else { continue }
                for h in parts[0].split(separator: ",") {
                    var name = String(h)
                    // [host]:port
                    if name.hasPrefix("["), let end = name.firstIndex(of: "]") {
                        name = String(name[name.index(after: name.startIndex)..<end])
                    }
                    if !name.isEmpty, !out.contains(name) { out.append(name) }
                }
            }
        }
        let isAddress: (String) -> Bool = { $0.contains(":") || $0.allSatisfy { $0.isNumber || $0 == "." } }
        return out.filter { !isAddress($0) } + out.filter(isAddress)
    }
}

/// Files under ~/.config/se-sign/desk (or $SESIGN_DESK_HOME for tests).
public struct DeskStore {
    /// Where a desk key's private half lives.
    public enum Source: String, Codable {
        /// A YubiKey (or any key) in the owner's ssh-agent. Signing needs a touch.
        case agent
        /// The Mac's own Secure Enclave, guarded by Touch ID. Kept as an encrypted blob that only
        /// this Mac's Secure Enclave can load, so it cannot be exported.
        case enclave
    }

    public struct DeskKey: Codable, Equatable {
        public var name: String
        public var line: String
        public var source: Source?
        public init(name: String, line: String, source: Source = .agent) {
            self.name = name
            self.line = line
            self.source = source
        }
        public var blob: Data { (try? SSHPublicKey(line: line))?.blob ?? Data() }
        public var isEnclave: Bool { source == .enclave }
    }

    public let dir: URL

    public init(dir: URL? = nil) {
        if let dir {
            self.dir = dir
        } else if let h = ProcessInfo.processInfo.environment["SESIGN_DESK_HOME"] {
            self.dir = URL(fileURLWithPath: h)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            self.dir = home.appendingPathComponent(".config/se-sign/desk")
            for line in Self.migrate(from: home.appendingPathComponent("Library/Application Support/SE Sign Desk"), to: self.dir) {
                print("se-sign-desk: \(line)")
            }
        }
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    /// The files the desk keeps. The Secure Enclave blobs (`enclave-*.key`, `transport.se`) load
    /// only on this Mac's Secure Enclave, so moving them to another folder is safe.
    static func isStateFile(_ name: String) -> Bool {
        ["relays.json", "keys.json", "pins.json", "transport.se", "SESign.icns"].contains(name)
            || (name.hasPrefix("enclave-") && name.hasSuffix(".key"))
    }

    /// Moves the state of an older install (the folder in ~/Library/Application Support) to `new`.
    /// It runs only while `new` holds no pairing state, so it never mixes two pairings. A file
    /// that is already in `new` (the icon the installer puts there) stays as it is. Returns one
    /// line for each step, for the log.
    @discardableResult
    static func migrate(from old: URL, to new: URL) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: old.path) else { return [] }
        let paired = ["relays.json", "keys.json", "transport.se"].contains { fm.fileExists(atPath: new.appendingPathComponent($0).path) }
        guard !paired else { return [] }
        var out: [String] = []
        do {
            try fm.createDirectory(at: new, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: new.path)
        } catch {
            return ["could not make \(new.path): \(error)"]
        }
        for name in names.sorted() where isStateFile(name) {
            let src = old.appendingPathComponent(name), dst = new.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) {
                try? fm.removeItem(at: src)
                continue
            }
            do {
                try fm.moveItem(at: src, to: dst)
                try fm.setAttributes([.posixPermissions: name == "SESign.icns" ? 0o644 : 0o600], ofItemAtPath: dst.path)
                out.append("moved \(name) to \(new.path)")
            } catch {
                out.append("could not move \(name): \(error)")
            }
        }
        // Remove the old folder when nothing else is left in it.
        if let left = try? fm.contentsOfDirectory(atPath: old.path), left.filter({ $0 != ".DS_Store" }).isEmpty {
            try? fm.removeItem(at: old)
        }
        return out
    }

    private func load<T: Decodable>(_ name: String, _ t: T.Type) -> T? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    /// For a write: `empty` only when the file does not exist. A file that cannot be read or
    /// decoded throws, so a write never replaces it with less.
    private func loadForWrite<T: Decodable>(_ name: String, empty: T) throws -> T {
        let url = dir.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }
        do {
            return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
        } catch {
            throw KeyError("\(url.path) cannot be read (\(error)). SE Sign does not write over it. Fix or move the file, then try again.")
        }
    }

    /// Runs `body` while this process holds an advisory lock (flock) on store.lock in the desk
    /// folder. The CLI and the window take it around each read-modify-write of keys.json,
    /// relays.json, and pins.json, so neither loses the other's change. Never nest it: a second
    /// lock in the same process waits for the first.
    public func withLock<T>(_ body: () throws -> T) throws -> T {
        let path = dir.appendingPathComponent("store.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw KeyError("cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw KeyError("cannot lock \(path): \(String(cString: strerror(errno)))") }
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// keys.json for a write. Throws when it exists but cannot be read.
    public func keysForWrite() throws -> [DeskKey] { try loadForWrite("keys.json", empty: []) }
    /// relays.json for a write. Throws when it exists but cannot be read.
    public func relaysForWrite() throws -> [Relay] { try loadForWrite("relays.json", empty: []) }

    /// Under the lock: reads keys.json, passes it to `change`, and saves what it returns.
    @discardableResult
    public func updateKeys(_ change: ([DeskKey]) throws -> [DeskKey]) throws -> [DeskKey] {
        try withLock {
            let new = try change(try keysForWrite())
            try saveKeys(new)
            return new
        }
    }

    /// Under the lock: reads relays.json, passes it to `change`, and saves what it returns.
    @discardableResult
    public func updateRelays(_ change: ([Relay]) throws -> [Relay]) throws -> [Relay] {
        try withLock {
            let new = try change(try relaysForWrite())
            try saveRelays(new)
            return new
        }
    }

    /// Under the lock: reads pins.json, passes it to `change`, and saves what it returns.
    public func updatePins(_ change: ([String: String]) throws -> [String: String]) throws {
        try withLock { try savePins(try change(try loadForWrite("pins.json", empty: [:]))) }
    }

    private func save<T: Encodable>(_ name: String, _ v: T) throws {
        let url = dir.appendingPathComponent(name)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(v).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Mac Secure Enclave signing keys

    /// The file that holds a Mac key's Secure Enclave handle. Public for the desk's messages.
    public func enclaveURL(_ name: String) -> URL { dir.appendingPathComponent("enclave-\(name).key") }

    /// Makes a Secure Enclave signing key on this Mac. With `userCheck`, every signature needs
    /// Touch ID (current enrolment only), or the login password on a Mac without Touch ID. Tests
    /// pass false. The key is P-256, the type OpenSSH and the phone's checks accept.
    @discardableResult
    public func makeEnclaveKey(_ name: String, userCheck: Bool = true) throws -> DeskKey {
        guard SecureEnclave.isAvailable else { throw KeyError("This Mac has no Secure Enclave.") }
        var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
        if userCheck {
            let la = LAContext()
            flags.insert(la.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) ? .biometryCurrentSet : .userPresence)
        }
        var err: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &err) else {
            throw err!.takeRetainedValue() as Error
        }
        let url = enclaveURL(name)
        // Never over another key's blob: that would destroy the key for good.
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw KeyError("\(url.path) already exists. SE Sign does not write over a key file. Use another name, or delete that key first.")
        }
        let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
        try k.dataRepresentation.write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let blob = SSHSignature.p256PublicKeyBlob(x963: k.publicKey.x963Representation)
        return DeskKey(name: name, line: try SSHPublicKey(blob: blob).line(comment: "mac-se-\(name)"), source: .enclave)
    }

    /// Signs with a Mac Secure Enclave key. Touch ID shows here when the key needs it.
    public func enclaveSign(_ name: String, _ data: Data, reason: String) throws -> Data {
        let blob = try Data(contentsOf: enclaveURL(name))
        let ctx = LAContext()
        ctx.localizedReason = reason
        let k = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: ctx)
        return SSHSignature.ecdsaP256Blob(raw: try k.signature(for: data).rawRepresentation)
    }

    public var relays: [Relay] { load("relays.json", [Relay].self) ?? [] }
    public func saveRelays(_ r: [Relay]) throws { try save("relays.json", r) }
    public var keys: [DeskKey] { load("keys.json", [DeskKey].self) ?? [] }
    public func saveKeys(_ k: [DeskKey]) throws { try save("keys.json", k) }
    public var pins: [String: String] { load("pins.json", [String: String].self) ?? [:] }
    public func savePins(_ p: [String: String]) throws { try save("pins.json", p) }

    /// The desk's transport key: a Secure Enclave key on the Mac, kept as its encrypted
    /// dataRepresentation, which only this Mac's Secure Enclave can load. It signs API calls only.
    public func transport() throws -> TransportSigner {
        if ProcessInfo.processInfo.environment["SESIGN_DESK_SOFTWARE_TRANSPORT"] == "1" {
            // Tests only: a software key in the test's own folder.
            let url = dir.appendingPathComponent("transport.soft")
            if let d = try? Data(contentsOf: url), let k = try? P256.Signing.PrivateKey(rawRepresentation: d) {
                return SoftwareTransport(key: k)
            }
            let k = P256.Signing.PrivateKey()
            try k.rawRepresentation.write(to: url, options: .atomic)
            return SoftwareTransport(key: k)
        }
        guard SecureEnclave.isAvailable else { throw KeyError("This Mac has no Secure Enclave.") }
        let url = dir.appendingPathComponent("transport.se")
        if let d = try? Data(contentsOf: url) {
            return EnclaveDeskTransport(key: try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: d))
        }
        let k = try SecureEnclave.P256.Signing.PrivateKey()
        try k.dataRepresentation.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return EnclaveDeskTransport(key: k)
    }
}

struct EnclaveDeskTransport: TransportSigner {
    let key: SecureEnclave.P256.Signing.PrivateKey
    var publicPoint: Data? { key.publicKey.x963Representation }
    func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
}

struct SoftwareTransport: TransportSigner {
    let key: P256.Signing.PrivateKey
    var publicPoint: Data? { key.publicKey.x963Representation }
    func sign(_ data: Data) throws -> Data { try key.signature(for: data).derRepresentation }
}

/// Picks the YubiKey keys from the agent: PIV 9c ("Digital Signature") is yk-git, and PIV 9a
/// ("PIV Authentication") is yk-login. Only ECDSA P-256 keys qualify.
public enum DeskKeys {
    public static func pick(from ids: [AgentClient.Identity]) -> [String: AgentClient.Identity] {
        var out: [String: AgentClient.Identity] = [:]
        for id in ids {
            guard let k = try? SSHPublicKey(blob: id.blob), k.type == "ecdsa-sha2-nistp256" else { continue }
            if id.comment.contains("Digital Signature") { out["yk-git"] = id }
            if id.comment.contains("PIV Authentication") { out["yk-login"] = id }
            // Slot 9d holds the SSH certificate authority key (design: "Method ssh-ca").
            if id.comment.contains("Key Management") { out["yk-ca"] = id }
        }
        return out
    }
}

extension DeskStore {
    /// Destroys a Mac Secure Enclave key: overwrites its blob with zeros, then removes the file.
    /// The blob is the only handle to the key (there is no keychain item), so the key is gone.
    public func destroyEnclaveKey(_ name: String) throws {
        guard KeyNames.isValidRelayName(name) else { throw KeyError("bad key name") }
        let url = enclaveURL(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        if let h = try? FileHandle(forWritingTo: url) {
            let size = (try? h.seekToEnd()) ?? 0
            try? h.seek(toOffset: 0)
            try? h.write(contentsOf: Data(count: Int(size)))
            try? h.synchronize()
            try? h.close()
        }
        try FileManager.default.removeItem(at: url)
    }
}

/// Adds and deletes single desk keys (design: "Adding and deleting keys"), then sends the whole
/// key set to every paired relay (`POST /v1/keys`). A relay that does not take it is marked
/// `keysStale`, and the poll loop tries it again.
///
/// Every delete goes: remove from keys.json, destroy the key material, sync the relays. The
/// window and the CLI ask the owner first (a dialog, then the typed key name); these functions
/// check the typed name again.
public final class DeskKeyManager: @unchecked Sendable {
    public struct SyncReport: Equatable {
        public var synced: [String] = []
        /// Relay name: why not.
        public var failed: [String: String] = [:]
        public var summary: String { DeskKeyRules.syncSummary(synced: synced, failed: failed) }
        public init() {}
    }

    public struct Outcome {
        /// False when the key material was not (fully) made or destroyed.
        public var ok: Bool
        public var message: String
        public var sync: SyncReport
        /// The message and which relays took the change.
        public var text: String {
            let s = sync.synced.isEmpty && sync.failed.isEmpty ? "" : " " + sync.summary
            return message + s
        }
    }

    let store: DeskStore
    let agentSocket: String
    let transport: () throws -> TransportSigner
    let session: URLSession?

    /// Makes a Mac Secure Enclave key. Tests make one without Touch ID, or a software stand-in.
    public var makeEnclaveKey: (String) throws -> DeskStore.DeskKey
    /// Loads the YubiKey into the agent with the PIN. Returns nil or the error.
    public var loadYubiKey: (_ pin: String, _ agentSocket: String) -> String? = YubiKeyLoader.load
    /// The serial of the one YubiKey plugged in, or a refusal. No PIN.
    public var yubiKeySerial: () throws -> String = YubiKeyManager.serial
    /// Slot, the key's SSH blob in keys.json, the serial the owner confirmed (if any). No PIN.
    public var yubiKeyTarget: (KeyNames.YubiKeySlot, Data, String?) throws -> YubiKeyManager.Target = YubiKeyManager.target
    /// Slot, PIN, serial.
    public var yubiKeyCreate: (KeyNames.YubiKeySlot, String, String) throws -> Data = YubiKeyManager.create
    /// Target, the key's SSH blob in keys.json, PIN.
    public var yubiKeyDelete: (YubiKeyManager.Target, Data, String) throws -> String = YubiKeyManager.delete

    public init(store: DeskStore, agentSocket: String, transport: @escaping () throws -> TransportSigner,
                session: URLSession? = nil) {
        self.store = store
        self.agentSocket = agentSocket
        self.transport = transport
        self.session = session
        self.makeEnclaveKey = { name in try store.makeEnclaveKey(name) }
    }

    typealias Refusal = DeskKeyRules.Refusal

    /// The keys the agent shows for each YubiKey slot name.
    public func agentYubiKeys() -> [String: AgentClient.Identity] {
        guard !agentSocket.isEmpty else { return [:] }
        var agent = AgentClient(socketPath: agentSocket)
        agent.timeout = 5
        return DeskKeys.pick(from: (try? agent.identities()) ?? [])
    }

    /// `keys`: keys.json as read for the write (under the store lock when it saves after).
    private func checkRemoval(_ name: String, confirm: String, keys: [DeskStore.DeskKey]) throws {
        if let r = DeskKeyRules.confirmationRefusal(typed: confirm, name: name) { throw r }
        let paired = try !store.relaysForWrite().isEmpty
        if let r = DeskKeyRules.removalRefusal(name: name, existing: keys.map(\.name), relaysPaired: paired) { throw r }
    }

    /// Checks the PIN once, by loading the YubiKey into the agent (one PIN try, as any wrong PIN).
    /// Nothing else uses the PIN when this fails. The load removes the YubiKey from the agent
    /// first (`ssh-add -e`), so after a failure the agent shows no YubiKey keys.
    /// `creating`: the check comes before a create, so the message tells how to make the first
    /// key of a YubiKey that has none (libykcs11 shows no slot then, and the load fails).
    private func checkPIN(_ pin: String, creating: Bool = false) throws {
        guard let err = loadYubiKey(pin, agentSocket) else { return }
        var text = "The PIN did not load the YubiKey into the ssh-agent (\(err)). SE Sign did not try the PIN again, and did not change the YubiKey or the key list. Check the PIN: the YubiKey locks after 3 wrong PINs."
        text += " The check unloaded the YubiKey from the ssh-agent. To load it again, run yk-load, or: ssh-add -s \(YubiKeyLoader.provider)."
        if creating {
            text += " A YubiKey with no keys at all cannot load, so SE Sign cannot check the PIN: make its first key by hand with ykman (see the SE Sign README), then make the others here."
        }
        throw Refusal(text)
    }

    // MARK: Mac Secure Enclave keys

    /// Makes a Mac Secure Enclave key named by `KeyNames.make` (mac-login, mac-git-oss, ...).
    /// Refused when keys.json has the name, or a key file for it exists already.
    public func createMacKey(kind: KeyKind, label: String) async throws -> Outcome {
        var made: DeskStore.DeskKey?
        do {
            try store.updateKeys { keys in
                let name = try DeskKeyRules.newMacKeyName(kind: kind, label: label, existing: keys.map(\.name))
                guard !FileManager.default.fileExists(atPath: store.enclaveURL(name).path) else {
                    throw Refusal("\(store.enclaveURL(name).path) already exists, but keys.json has no \(name). SE Sign does not write over a key file. Use another label, or move the file away.")
                }
                let k = try makeEnclaveKey(name)
                made = k
                return keys + [k]
            }
        } catch {
            // The key was made but not saved: destroy it, so no file is left without an entry.
            if let made { try? store.destroyEnclaveKey(made.name) }
            throw error
        }
        guard let k = made else { throw Refusal("No key was made.") }
        let name = k.name
        let fp = (try? SSHPublicKey(line: k.line))?.fingerprint ?? "?"
        return Outcome(ok: true, message: "Made \(name) (\(fp)) in the Mac's Secure Enclave.", sync: await sync())
    }

    /// Deletes a Mac Secure Enclave key for good.
    public func deleteMacKey(_ name: String, confirm: String) async throws -> Outcome {
        try store.updateKeys { keys in
            guard keys.contains(where: { $0.name == name && $0.isEnclave }) else {
                throw Refusal("\(name) is not a Mac Secure Enclave key.")
            }
            try checkRemoval(name, confirm: confirm, keys: keys)
            return keys.filter { $0.name != name }
        }
        var ok = true, message = "Deleted \(name). It cannot sign again."
        do { try store.destroyEnclaveKey(name) } catch {
            ok = false
            message = "Removed \(name) from SE Sign, but could not delete \(store.enclaveURL(name).path): \(error)"
        }
        return Outcome(ok: ok, message: message, sync: await sync())
    }

    // MARK: YubiKey keys

    /// Takes a YubiKey key out of SE Sign. The key stays on the YubiKey.
    public func removeYubiKeyKey(_ name: String, confirm: String) async throws -> Outcome {
        try store.updateKeys { keys in
            guard keys.contains(where: { $0.name == name && !$0.isEnclave }) else {
                throw Refusal("\(name) is not a YubiKey key in SE Sign.")
            }
            try checkRemoval(name, confirm: confirm, keys: keys)
            return keys.filter { $0.name != name }
        }
        return Outcome(ok: true, message: "Removed \(name) from SE Sign. The key stays on the YubiKey.", sync: await sync())
    }

    /// Adds a key that the agent shows for a YubiKey slot and keys.json lacks.
    public func addFromYubiKey(_ name: String) async throws -> Outcome {
        guard KeyNames.yubiKeySlot(named: name) != nil else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard let id = agentYubiKeys()[name], let pub = try? SSHPublicKey(blob: id.blob) else {
            throw Refusal("The ssh-agent shows no key for \(name). Plug in the YubiKey and load it (yk-load).")
        }
        try store.updateKeys { keys in
            guard !keys.contains(where: { $0.name == name }) else { throw Refusal("SE Sign already has \(name).") }
            guard !keys.contains(where: { $0.blob == id.blob }) else { throw Refusal("SE Sign already has this key under another name.") }
            return keys + [.init(name: name, line: pub.line(comment: "yubikey-\(name)"), source: .agent)]
        }
        return Outcome(ok: true, message: "Added \(name) (\(pub.fingerprint)) from the YubiKey.", sync: await sync())
    }

    /// Makes a key in an empty YubiKey slot, loads it into the agent, and adds it. Only with
    /// exactly one YubiKey plugged in; every ykman call goes to that YubiKey. A wrong PIN costs
    /// one try: after a failure nothing uses the PIN again.
    public func createOnYubiKey(_ name: String, pin: String) async throws -> Outcome {
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard try !store.keysForWrite().contains(where: { $0.name == name }) else { throw Refusal("SE Sign already has \(name).") }
        guard DeskKeyRules.isPlausiblePIN(pin) else { throw Refusal("A YubiKey PIN has 6 to 8 characters.") }
        let serial = try yubiKeySerial()
        // A wrong PIN must fail before any ykman write: ykman's first PIN use is the certificate
        // step, after the key exists. So the PIN is checked every time, by loading the YubiKey
        // into the agent. When that fails for any reason, nothing is written.
        try checkPIN(pin, creating: true)
        let point = try yubiKeyCreate(slot, pin, serial)
        let blob = SSHSignature.p256PublicKeyBlob(x963: point)
        let pub = try SSHPublicKey(blob: blob)
        try store.updateKeys { keys in
            keys.filter { $0.name != name } + [.init(name: name, line: pub.line(comment: "yubikey-\(name)"), source: .agent)]
        }
        var message = "Made \(name) (\(pub.fingerprint)) in slot \(slot.slot) of YubiKey \(serial)."
        // The check and ykman took the PIN, so this reload uses a PIN known to work.
        if let err = loadYubiKey(pin, agentSocket) {
            message += " The ssh-agent did not load it (\(err)): the first request asks for the PIN."
        } else if let id = agentYubiKeys()[name], id.blob != blob {
            message += " Warning: the ssh-agent shows another key for slot \(slot.slot)."
        }
        return Outcome(ok: true, message: message, sync: await sync())
    }

    /// The YubiKey and slot that a delete of `name` would act on: the one YubiKey plugged in,
    /// and only when its slot holds the key keys.json has for `name`. No PIN. The window and the
    /// CLI show its serial and fingerprint before they ask for the PIN.
    public func yubiKeyDeleteTarget(_ name: String) throws -> YubiKeyManager.Target {
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard let key = try store.keysForWrite().first(where: { $0.name == name }) else {
            throw Refusal("SE Sign has no key named \(name). It deletes only a YubiKey key that it holds.")
        }
        guard !key.isEnclave else { throw Refusal("\(name) is not a YubiKey key.") }
        return try yubiKeyTarget(slot, key.blob, nil)
    }

    /// Deletes a key from the YubiKey and from SE Sign. Only with the setting "Allow deleting
    /// keys from the YubiKey" on (`allowed`); the caller turns the setting off after each try.
    ///
    /// Before any PIN use or change: exactly one YubiKey (by serial, and `serial` when the owner
    /// confirmed one), and its slot holds the same key as keys.json. Then the PIN is checked once.
    /// A wrong PIN stops there. The agent is loaded again only after a delete.
    public func deleteFromYubiKey(_ name: String, confirm: String, pin: String, allowed: Bool, serial: String? = nil) async throws -> Outcome {
        guard allowed else { throw Refusal("Turn on \"Allow deleting keys from the YubiKey\" first.") }
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard DeskKeyRules.isPlausiblePIN(pin) else { throw Refusal("A YubiKey PIN has 6 to 8 characters.") }
        if let r = DeskKeyRules.confirmationRefusal(typed: confirm, name: name) { throw r }
        let keys = try store.keysForWrite()
        guard let key = keys.first(where: { $0.name == name }) else {
            throw Refusal("SE Sign has no key named \(name). It deletes only a YubiKey key that it holds.")
        }
        guard !key.isEnclave else { throw Refusal("\(name) is not a YubiKey key.") }
        try checkRemoval(name, confirm: confirm, keys: keys)
        let target = try yubiKeyTarget(slot, key.blob, serial)
        try checkPIN(pin)
        // Out of SE Sign first, so a failed YubiKey step leaves no key that the relays still send.
        try store.updateKeys { now in
            guard now.contains(where: { $0.name == name && $0.blob == key.blob }) else {
                throw Refusal("keys.json changed meanwhile. Nothing deleted from the YubiKey. Try again.")
            }
            try checkRemoval(name, confirm: confirm, keys: now)
            return now.filter { $0.name != name }
        }
        var ok = true
        var message: String
        do {
            message = try yubiKeyDelete(target, key.blob, pin)
            message += " (YubiKey \(target.serial), \(target.fingerprint))"
            // Load the YubiKey again, so the agent drops the deleted key. With no key left,
            // ssh-add can fail: that is fine.
            _ = loadYubiKey(pin, agentSocket)
        } catch {
            ok = false
            message = "Removed \(name) from SE Sign, but the YubiKey delete failed: \(error)"
        }
        return Outcome(ok: ok, message: message, sync: await sync())
    }

    // MARK: Relays

    /// Sends every key to every paired relay (or only the stale ones), and records which did
    /// not take it in relays.json (`keysStale`).
    public func sync(onlyStale: Bool = false) async -> SyncReport {
        var report = SyncReport()
        let relays = store.relays.filter { !onlyStale || $0.keysStale == true }
        guard !relays.isEmpty else { return report }
        var results: [String: Bool] = [:]
        // A keys.json that cannot be read, or holds no keys, is never sent: a relay that takes
        // it would drop every key. Those relays stay (or become) stale, so the poll loop tries
        // again after the owner fixes the file.
        let keys: [DeskStore.DeskKey]
        do { keys = try store.keysForWrite() } catch {
            for r in relays { report.failed[r.name] = "\(error)" }
            markStale(relays)
            return report
        }
        guard !keys.isEmpty else {
            for r in relays { report.failed[r.name] = "keys.json holds no keys, so SE Sign does not send it" }
            markStale(relays)
            return report
        }
        var lines: [String: String] = [:]
        for k in keys { lines[k.name] = k.line }
        do {
            let t = try transport()
            for r in relays {
                do {
                    try await RelayClient(relay: r, signer: t, session: session, useLocal: true).updateKeys(lines)
                    report.synced.append(r.name)
                    results[r.rk] = true
                } catch {
                    report.failed[r.name] = "\(error)"
                    results[r.rk] = false
                }
            }
        } catch {
            for r in relays {
                report.failed[r.name] = "no transport key: \(error)"
                results[r.rk] = false
            }
        }
        record(results, sent: lines)
        return report
    }

    private func markStale(_ relays: [Relay]) {
        var results: [String: Bool] = [:]
        for r in relays { results[r.rk] = false }
        record(results)
    }

    /// Sets `keysStale` from `results` (rk: sent). Reads relays.json again under the lock: a
    /// pairing or the poll loop may have changed it meanwhile. A relays.json that cannot be read
    /// stays as it is.
    ///
    /// `sent` is the key set this sync sent. Two syncs can overlap (the poll loop's retry, the
    /// window, the CLI), and the older set can reach a relay last. So a relay counts as synced
    /// only while keys.json still holds `sent`. Otherwise it stays stale, and the next retry
    /// sends the newest set.
    private func record(_ results: [String: Bool], sent: [String: String]? = nil) {
        _ = try? store.updateRelays { relays in
            var changed = false
            if let sent {
                var current: [String: String] = [:]
                if let keys = try? store.keysForWrite() { for k in keys { current[k.name] = k.line } }
                changed = current != sent
            }
            var now = relays
            for i in now.indices {
                if let ok = results[now[i].rk] { now[i].keysStale = ok && !changed ? nil : true }
            }
            return now
        }
    }
}

/// Is the owner at this Mac? Unlocked, and the keyboard or mouse used in the last 2 minutes.
public enum DeskPresence {
    public static let idleLimit: TimeInterval = 120

    /// Seconds since the last keyboard or mouse input (IOHIDSystem's HIDIdleTime).
    public static func idleSeconds() -> TimeInterval? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOHIDSystem"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let v = IORegistryEntryCreateCFProperty(svc, "HIDIdleTime" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? NSNumber else { return nil }
        return v.doubleValue / 1_000_000_000
    }

    /// True when the console is locked (the login window or the lock screen is up).
    public static func screenLocked() -> Bool {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(root) }
        guard let v = IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool else { return false }
        return v
    }

    public static func atDesk() -> Bool {
        !screenLocked() && (idleSeconds() ?? .infinity) < idleLimit
    }
}

/// Set once, from any thread: why a request ended on another device.
final class EndedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ s: String) { lock.lock(); v = s; lock.unlock() }
}

/// One polling pass over every paired relay. Each request is handled once.
public final class DeskSigner {
    let store: DeskStore
    let agent: AgentClient
    let approver: DeskApprover
    let transport: TransportSigner
    let session: URLSession?
    private var handled = Set<String>()

    public init(store: DeskStore, agent: AgentClient, approver: DeskApprover, transport: TransportSigner,
                session: URLSession? = nil) {
        self.store = store
        self.agent = agent
        self.approver = approver
        self.transport = transport
        self.session = session
    }

    var context: CheckContext {
        var blobs: [String: Data] = [:]
        for k in store.keys { blobs[k.name] = k.blob }
        return CheckContext(keyBlobs: blobs, hostPins: store.pins)
    }

    /// For tests: replaces the USB check for a YubiKey.
    public var yubiKeyPlugged: () -> Bool = YubiKeyLoader.isPluggedIn
    /// For tests: replaces loading the YubiKey into the agent. Returns nil or the error.
    public var loadYubiKey: (_ pin: String, _ agentSocket: String) -> String? = YubiKeyLoader.load

    /// How often an open card checks whether another device answered. Tests make it shorter.
    public var watchInterval: UInt64 = 2_000_000_000

    /// For tests: replaces the real presence sensing.
    public var presenceProbe: () -> Bool = DeskPresence.atDesk
    private var lastPresence: [String: (Bool, [String], Date)] = [:]

    /// The keys that can sign right now: YubiKey keys only while the YubiKey is in the agent,
    /// and the Mac's own keys only while the screen is unlocked.
    func availableKeys(unlocked: Bool) -> [String] {
        let inAgent = Set(((try? agent.identities()) ?? []).map(\.blob))
        // A YubiKey that is plugged in but not loaded can still sign: the card asks for its PIN.
        let plugged = yubiKeyPlugged()
        return store.keys.filter { $0.isEnclave ? unlocked : (inAgent.contains($0.blob) || plugged) }.map(\.name).sorted()
    }

    /// Reports presence when it changes, and at least every 10 seconds.
    func reportPresence(_ client: RelayClient, relay: Relay, log: inout [String]) async {
        let active = presenceProbe()
        let keys = availableKeys(unlocked: !DeskPresence.screenLocked())
        if let last = lastPresence[relay.rk], last.0 == active, last.1 == keys, Date().timeIntervalSince(last.2) < 10 { return }
        do {
            try await client.presence(active: active, keys: keys)
            if lastPresence[relay.rk]?.0 != active { log.append("\(relay.name): presence \(active ? "at the desk" : "away")") }
            lastPresence[relay.rk] = (active, keys, Date())
        } catch {
            log.append("\(relay.name): presence not sent (\(error))")
        }
    }

    /// Per relay rk: true when the last poll reached it. Read it on the task that calls pollOnce.
    public private(set) var reachable: [String: Bool] = [:]

    /// When the next retry of stale relays may run (`Relay.keysStale`).
    private var nextStaleRetry = Date.distantPast

    /// Sends the key set again to relays that did not take the last change, at most every 30 s.
    func retryStaleKeys(log: inout [String]) async {
        guard store.relays.contains(where: { $0.keysStale == true }), Date() >= nextStaleRetry else { return }
        nextStaleRetry = Date().addingTimeInterval(30)
        let t = transport
        let report = await DeskKeyManager(store: store, agentSocket: agent.socketPath, transport: { t }, session: session)
            .sync(onlyStale: true)
        for name in report.synced { log.append("\(name): keys sent") }
        for (name, why) in report.failed { log.append("\(name): keys not sent (\(why))") }
    }

    /// Returns one log line per request it handled.
    /// Per relay rk: a relay that no route reached is skipped until then, so it cannot hold
    /// up the poll of the others on every round (each try may wait for a timeout).
    private var skipUntil: [String: Date] = [:]
    private var skipFor: [String: TimeInterval] = [:]
    /// The first and longest wait before a relay that no route reached is polled again.
    /// Tests make them shorter.
    public var unreachableFirst: TimeInterval = 10
    public var unreachableMax: TimeInterval = 60

    public func pollOnce() async -> [String] {
        var log: [String] = []
        await retryStaleKeys(log: &log)
        let now = Date()
        for relay in store.relays {
            if let until = skipUntil[relay.rk], until > now { continue }
            let client = RelayClient(relay: relay, signer: transport, session: session, useLocal: true)
            await reportPresence(client, relay: relay, log: &log)
            let pending: [SignRequest]
            do { pending = try await client.pending() } catch {
                reachable[relay.rk] = false
                log.append("\(relay.name): \(error)")
                // No answer at all (no HTTP status): wait before the next try.
                if (error as? RelayError)?.status == nil {
                    let wait = min(skipFor[relay.rk].map { $0 * 2 } ?? unreachableFirst, unreachableMax)
                    skipFor[relay.rk] = wait
                    skipUntil[relay.rk] = Date().addingTimeInterval(wait)
                }
                continue
            }
            skipFor[relay.rk] = nil
            skipUntil[relay.rk] = nil
            reachable[relay.rk] = true
            for r in pending where !handled.contains(relay.rk + r.id) {
                handled.insert(relay.rk + r.id)
                log.append(await handle(r, relay: relay, client: client))
            }
        }
        return log
    }

    func handle(_ r: SignRequest, relay: Relay, client: RelayClient) async -> String {
        // Fetch again, so the signed response for this exact id is what gets checked.
        guard let fresh = try? await client.fetch(r.id).request(), fresh.id == r.id else {
            return "\(relay.name) \(r.id): fetch failed"
        }
        var review = Checks.review(fresh, relay: relay, context: context)
        // An unknown login host: name it from this Mac's known_hosts, and let the card trust it.
        if let fp = review.unknownHostKey {
            let known = KnownHosts.names(for: fp)
            if !known.isEmpty {
                // The name typed in the ssh command comes first; known_hosts may hold only addresses.
                review.suggestedHostName = review.suggestedHostName ?? known.first
                review.rows.insert(.init("checkmark.circle", "ssh knows", known.prefix(4).joined(separator: ", ")),
                                   at: min(2, review.rows.count))
            }
            approver.offerTrust { [store] name in
                let saved: Void? = try? store.updatePins { pins in
                    var p = pins
                    p[fp] = name
                    return p
                }
                guard saved != nil else { return nil }
                return Checks.review(fresh, relay: relay, context: self.context)
            }
        } else {
            approver.offerTrust(nil)
        }
        let tag = "\(relay.name) \(review.kindLabel.lowercased()) \"\(review.title)\""
        guard review.status == .approvable else {
            if case .refused(let why) = review.status {
                approver.tellRefused(review, reason: why)
                _ = try? await client.answer(fresh.id, approve: false)
                return "\(tag): refused (\(why))"
            }
            return "\(tag): not pending"
        }
        // A YubiKey request with no YubiKey in the agent fails at once, instead of a dialog that
        // can only end in an error.
        let left = max(5, TimeInterval(fresh.expires) - Date().timeIntervalSince1970 - 3)
        if let key = store.keys.first(where: { $0.name == fresh.key }), !key.isEnclave,
           let ids = try? agent.identities(), !ids.contains(where: { $0.blob == key.blob }) {
            // Plugged in but not loaded (yk-load not run, or the YubiKey was unplugged): the card
            // asks for the PIN, loads it, and the PIN entry counts as Approve.
            if yubiKeyPlugged() {
                return await unlockAndSign(fresh, review: review, key: key, relay: relay, client: client, tag: tag,
                                           note: "The YubiKey is not loaded. Enter its PIN to load it and approve.")
            }
            // Another device was asked too: leave the request to it, and do not deny it for all.
            if let others = fresh.others, !others.isEmpty { return "\(tag): skipped, YubiKey missing" }
            approver.tellRefused(review, reason: "the YubiKey for \(key.name) is not in the ssh-agent (plug it in, then add it with ssh-add -s <PKCS#11 library>)")
            _ = try? await client.answer(fresh.id, approve: false)
            return "\(tag): YubiKey missing"
        }
        // While the card is up, watch the request: an answer on another device closes it.
        let ended = EndedFlag()
        let watcher = Task { [approver] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: watchInterval)
                if Task.isCancelled { return }
                if let now = try? await client.fetch(fresh.id).request(), now.state != "pending" {
                    ended.set(now.result ?? now.state)
                    approver.dismiss()
                    return
                }
            }
        }
        let approved = approver.ask(review, request: fresh, timeout: left)
        watcher.cancel()
        if let why = ended.value { return "\(tag): \(why)" }
        guard approved else {
            _ = try? await client.answer(fresh.id, approve: false)
            return "\(tag): denied"
        }
        do {
            guard let key = store.keys.first(where: { $0.name == fresh.key }), let data = Data(base64Encoded: fresh.data) else {
                throw KeyError("no such key")
            }
            // The YubiKey signs after a touch, or the Mac's Secure Enclave after Touch ID.
            let sig: Data
            if key.isEnclave {
                sig = try signature(fresh, data: data, key: key, review: review, relay: relay)
            } else {
                do { sig = try signature(fresh, data: data, key: key, review: review, relay: relay) } catch {
                    // A YubiKey that forgot its PIN (it was unplugged) refuses to sign. Reloading
                    // with the PIN fixes that. A missed touch fails the same way: reloading does no harm.
                    guard yubiKeyPlugged() else { throw error }
                    return await unlockAndSign(fresh, review: review, key: key, relay: relay, client: client, tag: tag,
                                               note: "The YubiKey did not sign. If it forgot its PIN, enter the PIN to reload it, then touch it.")
                }
            }
            let after = try await client.answer(fresh.id, approve: true, signature: sig)
            return "\(tag): \(after.state)\(forTime(review))"
        } catch {
            return "\(tag): failed (\(error))"
        }
    }
}

extension DeskSigner {
    /// What Approve sends: a signature over `data`, or for a certificate method (`yk-ca`) the
    /// certificate for the time picked on the card, signed by the same key.
    func signature(_ r: SignRequest, data: Data, key: DeskStore.DeskKey, review: Review, relay: Relay) throws -> Data {
        let sign: (Data) throws -> Data = { [store, agent] bytes in
            if key.isEnclave {
                return try store.enclaveSign(key.name, bytes, reason: "approve \(review.kindLabel.lowercased()): \(review.title)")
            }
            return try agent.sign(key: key.blob, data: bytes)
        }
        guard let ca = Checks.check(for: key.name) as? SSHCertCheck else { return try sign(data) }
        return try ca.certificate(request: r, data: data, relayName: relay.name,
                                  duration: approver.pickedDuration() ?? review.durations.first, caKey: key.blob, sign: sign)
    }

    /// " for 15 min" after a certificate approval, for the log. Empty for other methods.
    func forTime(_ review: Review) -> String {
        guard !review.durations.isEmpty, let d = approver.pickedDuration() ?? review.durations.first else { return "" }
        return " for \(Review.durationLabel(d))"
    }

    /// Asks for the YubiKey PIN on the card, loads the YubiKey, and signs. At most
    /// YubiKeyLoader.maxTries PINs, so a typo cannot lock the PIN (3 wrong ones do).
    func unlockAndSign(_ r: SignRequest, review: Review, key: DeskStore.DeskKey, relay: Relay, client: RelayClient,
                       tag: String, note first: String) async -> String {
        var note = first
        for attempt in 1...YubiKeyLoader.maxTries {
            let left = max(5, TimeInterval(r.expires) - Date().timeIntervalSince1970 - 3)
            // An answer on another device closes the PIN card too.
            let ended = EndedFlag()
            let watcher = Task { [approver, watchInterval] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: watchInterval)
                    if Task.isCancelled { return }
                    if let now = try? await client.fetch(r.id).request(), now.state != "pending" {
                        ended.set(now.result ?? now.state)
                        approver.dismiss()
                        return
                    }
                }
            }
            let answer = approver.askPIN(review, request: r, timeout: left, note: note)
            watcher.cancel()
            if let why = ended.value { return "\(tag): \(why)" }
            guard let pin = answer, !pin.isEmpty else {
                if let others = r.others, !others.isEmpty { return "\(tag): PIN not entered, left to \(others.joined(separator: ", "))" }
                _ = try? await client.answer(r.id, approve: false)
                return "\(tag): denied"
            }
            if let err = loadYubiKey(pin, agent.socketPath) {
                note = attempt < YubiKeyLoader.maxTries
                    ? "That did not work (\(err)). Check the PIN: the YubiKey locks after 3 wrong PINs."
                    : ""
                continue
            }
            guard let data = Data(base64Encoded: r.data) else { return "\(tag): failed (bad data)" }
            do {
                let sig = try signature(r, data: data, key: key, review: review, relay: relay)
                let after = try await client.answer(r.id, approve: true, signature: sig)
                return "\(tag): \(after.state)\(forTime(review)) (YubiKey loaded)"
            } catch {
                return "\(tag): failed after loading (\(error))"
            }
        }
        if let others = r.others, !others.isEmpty { return "\(tag): YubiKey not loaded, left to \(others.joined(separator: ", "))" }
        _ = try? await client.answer(r.id, approve: false)
        return "\(tag): YubiKey not loaded"
    }
}

/// The real dialog, through osascript. The text goes in as an argument, never into the script.
public struct DialogApprover: DeskApprover {
    /// The app icon (the signature tile) for the dialogs, if installed. Otherwise a system icon.
    let iconPath: String?

    public init(iconPath: String? = nil) {
        self.iconPath = iconPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
    }

    /// "with icon (POSIX file (item n of argv))", or a system icon when there is no file.
    private func iconClause(_ index: Int, fallback: String) -> String {
        iconPath == nil ? "with icon \(fallback)" : "with icon (POSIX file (item \(index) of argv))"
    }

    static func text(_ v: Review) -> String {
        var lines = ["\(v.kindLabel): \(v.title)", ""]
        for row in v.rows {
            let mark = row.style == .vmSays ? " (VM says)" : (row.style == .danger ? " (!)" : "")
            lines.append("\(row.label)\(mark): \(row.value)")
        }
        if !v.body.isEmpty { lines.append(""); lines.append(contentsOf: v.body.prefix(12)) }
        return lines.joined(separator: "\n")
    }

    public func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> Bool {
        let script = """
        on run argv
          set r to display dialog (item 1 of argv) with title "SE Sign Desk" buttons {"Deny", "Approve"} \
        default button "Deny" cancel button "Deny" \(iconClause(3, fallback: "caution")) giving up after (item 2 of argv as integer)
          if gave up of r then return "timeout"
          return button returned of r
        end run
        """
        let how = request.key.hasPrefix("mac-") ? "Approve, then use Touch ID." : "Approve, then touch the YubiKey."
        return run(script, [Self.text(review) + "\n\n" + how, String(Int(timeout)), iconPath ?? ""]) == "Approve"
    }

    public func tellRefused(_ review: Review, reason: String) {
        let script = """
        on run argv
          display dialog (item 1 of argv) with title "SE Sign Desk: refused" buttons {"OK"} default button "OK" \
        \(iconClause(2, fallback: "stop")) giving up after 30
        end run
        """
        _ = run(script, ["Refused: \(reason)\n\n" + Self.text(review), iconPath ?? ""])
    }

    private func run(_ script: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, "--"] + args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
#endif
