#if os(macOS)
import CryptoKit
import Foundation
import IOKit
import LocalAuthentication
import Security

/// The desk signer (design: "Several signer devices"): the Mac fetches requests for its own keys,
/// runs the same checks as the phone, asks the owner in a dialog, and signs with the YubiKey
/// through the owner's ssh-agent.

/// What the owner did with a card.
public enum DeskAnswer: Equatable {
    /// An explicit Approve.
    case approved
    /// An explicit Deny: the button, Esc, or the close button. It ends the request everywhere.
    case denied
    /// No answer in time, or the card was dismissed. The desk then posts nothing.
    case timedOut
}

/// What the owner did with a card that asks for the YubiKey PIN.
public enum DeskPINAnswer: Equatable {
    /// Approve, with the PIN.
    case pin(String)
    case denied
    case timedOut
}

/// Asks the owner. DeskSigner shows one card at a time, and calls these on a background thread.
public protocol DeskApprover {
    func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer
    /// Tells the owner about a refused request. No choice is offered. DeskSigner has denied the
    /// request already, and calls dismiss() when a card waits.
    func tellRefused(_ review: Review, reason: String)
    /// Closes the card or the notice on screen, as if it timed out. Called from any thread, and
    /// possibly more than once.
    func dismiss()
    /// Sets what the next card's "Trust as" calls: pin the unknown host key under a name and
    /// return the review checked again. nil: no trust offered.
    func offerTrust(_ handler: ((String) -> Review?)?)
    /// Shows the request with a YubiKey PIN field: the YubiKey is plugged in but not loaded in
    /// the ssh-agent, or it forgot its PIN. `note` says why, or what went wrong on the last try.
    func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> DeskPINAnswer
    /// The time picked on the last card that ask or askPIN showed, for methods that offer one.
    /// nil: the method's first time.
    func pickedDuration() -> Int?
}

public extension DeskApprover {
    func dismiss() {}
    func offerTrust(_ handler: ((String) -> Review?)?) {}
    func askPIN(_ review: Review, request: SignRequest, timeout: TimeInterval, note: String) -> DeskPINAnswer { .timedOut }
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
    /// At most this many failed PIN tries in a row, over all requests and the window
    /// (YubiKeyPINTries). A YubiKey locks its PIN after 3 wrong ones.
    public static let maxTries = 2
    /// How long `ssh-add -e` and `ssh-add -s` may take. A stuck agent holds them for good.
    public static var removeTimeout: TimeInterval = 15
    public static var loadTimeout: TimeInterval = 60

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

    /// An error from `load` starts with this when the YubiKey never got the PIN.
    static let notTried = "the PIN was not used: "

    /// False when the YubiKey cannot have seen the PIN. Any other failure counts as a wrong PIN:
    /// ssh-add gives the same message for a wrong PIN and for most other faults.
    public static func usedPIN(_ error: String) -> Bool { !error.hasPrefix(notTried) }

    /// One load at a time: two at once would undo each other.
    private static let loading = NSLock()

    /// Removes the provider, then adds it again with the PIN. Returns nil on success, or why not.
    public static func load(pin: String, agentSocket: String) -> String? {
        guard FileManager.default.fileExists(atPath: provider) else { return notTried + "no PKCS#11 library at \(provider)" }
        guard DeskKeyRules.isPlausiblePIN(pin) else { return notTried + "a YubiKey PIN has 6 to 8 characters" }
        loading.lock()
        defer { loading.unlock() }
        var env = ProcessInfo.processInfo.environment
        env["SSH_AUTH_SOCK"] = agentSocket
        // It fails when the agent does not hold the library: that is fine.
        if YubiKeyManager.execute(sshAdd, ["-e", provider], env: env, stdin: Data(), timeout: removeTimeout).timedOut {
            return notTried + "the ssh-agent does not answer"
        }
        env["SSH_ASKPASS"] = askpass
        env["SSH_ASKPASS_REQUIRE"] = "force"
        env["DISPLAY"] = env["DISPLAY"] ?? ":0"
        env["SESIGN_ASKPASS"] = "1"
        let r = YubiKeyManager.execute(sshAdd, ["-s", provider], env: env, stdin: Data((pin + "\n").utf8), timeout: loadTimeout)
        if r.code == 0 { return nil }
        if r.timedOut { return "ssh-add timed out" }
        let msg = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let noAgent = msg.contains("connection to your authentication agent") || msg.contains("Error connecting to agent")
        return (r.inputTaken && !noAgent ? "" : notTried) + (msg.isEmpty ? "ssh-add failed (\(r.code))" : msg)
    }
}

/// Counts failed PIN tries since the last success, for the whole process: the approval cards and
/// the window share `shared`. A YubiKey locks its PIN after 3 wrong ones in a row, so SE Sign
/// stops after `YubiKeyLoader.maxTries`, until a load works or the owner loads the YubiKey by
/// hand. The count is in memory only: a restart of the desk forgets it. Thread-safe.
public final class YubiKeyPINTries: @unchecked Sendable {
    public static let shared = YubiKeyPINTries()
    private let lock = NSLock()
    private var failures = 0
    /// Loads that run now. Each one counts as a failure until it ends.
    private var running = 0
    /// Changes with each load, so an agent listing from before a load is not used after it.
    private var loads = 0
    /// The agent showed no YubiKey key since the last failure.
    private var gone = false

    public init() {}

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Failed tries since the last success.
    public var failed: Int { locked { failures } }
    /// True when the last tries failed, so that SE Sign takes no more PINs. A load that still
    /// runs does not count: its PIN can be right.
    var exhausted: Bool { locked { failures >= YubiKeyLoader.maxTries } }
    /// True while one more PIN cannot lock the YubiKey, even if the loads that run now fail.
    public var mayTry: Bool { locked { failures + running < YubiKeyLoader.maxTries } }

    /// Why SE Sign takes no more PINs.
    static var limitText: String {
        "\(YubiKeyLoader.maxTries) PIN tries failed. SE Sign does not try again, because the YubiKey locks after 3 wrong PINs. Load the YubiKey yourself: run yk-load, or: ssh-add -s \(YubiKeyLoader.provider)"
    }

    /// Runs one load, unless that could be the PIN try that locks the YubiKey. Returns nil on
    /// success, or why not.
    func attempt(_ load: () -> String?) -> String? {
        let ok: Bool = locked {
            guard failures + running < YubiKeyLoader.maxTries else { return false }
            running += 1
            loads += 1
            return true
        }
        guard ok else {
            return YubiKeyLoader.notTried + (exhausted ? Self.limitText : "another PIN try still runs")
        }
        let err = load()
        locked {
            running -= 1
            loads += 1
            if let err {
                if YubiKeyLoader.usedPIN(err) {
                    failures += 1
                    gone = false
                }
            } else {
                failures = 0
            }
        }
        return err
    }

    /// Take it before listing the agent's keys, and give it to `saw` with the result.
    var stamp: Int { locked { loads } }

    /// The agent showed (or did not show) a YubiKey key. A failed load leaves the agent without
    /// one, so a key that comes back later means that the owner loaded it with the right PIN.
    func saw(yubiKeyInAgent: Bool, stamp: Int) {
        locked {
            guard failures > 0, running == 0, stamp == loads else { return }
            if !yubiKeyInAgent { gone = true } else if gone { failures = 0 }
        }
    }
}

/// Host names from the Mac's own known_hosts files, by host key fingerprint. When the login
/// starts on this Mac, ssh checked the host key against the same files. A login that starts on
/// another machine used the files of that machine, so there the names are only what this Mac knows.
public enum KnownHosts {
    public static var files: [String] = [NSHomeDirectory() + "/.ssh/known_hosts", "/etc/ssh/ssh_known_hosts"]

    /// The fields of every line of every file.
    private static func lines() -> [[Substring]] {
        files.compactMap { try? String(contentsOfFile: $0, encoding: .utf8) }
            .flatMap { $0.split(whereSeparator: \.isNewline) }
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }) }
    }

    /// The fingerprint of any key blob, also of a type that SE Sign does not read.
    static func fingerprint(_ blob: Data) -> String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// True when a line marks this key as @revoked. ssh refuses such a key. The host names on
    /// the line do not matter here: a key that is revoked for one host is not trusted for another.
    public static func isRevoked(_ fingerprint: String) -> Bool {
        lines().contains { parts in
            guard parts.count >= 4, parts[0] == "@revoked", let blob = Data(base64Encoded: String(parts[3])) else { return false }
            return Self.fingerprint(blob) == fingerprint
        }
    }

    /// Every name a known_hosts line gives this fingerprint, names before addresses. Hashed
    /// entries, @revoked, and @cert-authority lines are skipped. None for a revoked key.
    public static func names(for fingerprint: String) -> [String] {
        guard !isRevoked(fingerprint) else { return [] }
        var out: [String] = []
        for parts in lines() {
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
        /// The Mac's own Secure Enclave, guarded by `protection`. Kept as an encrypted blob that only
        /// this Mac's Secure Enclave can load, so it cannot be exported.
        case enclave
    }

    public struct DeskKey: Codable, Equatable {
        public var name: String
        public var line: String
        public var source: Source?
        /// What guards a Mac Secure Enclave key. nil for a YubiKey key, and in files from before.
        public var protection: MacKeyProtection?
        public init(name: String, line: String, source: Source = .agent, protection: MacKeyProtection? = nil) {
            self.name = name
            self.line = line
            self.source = source
            self.protection = protection
        }
        public var blob: Data { (try? SSHPublicKey(line: line))?.blob ?? Data() }
        public var isEnclave: Bool { source == .enclave }
        /// "Touch ID", "login password", or both for a key from before the desk stored it.
        public var protectionText: String { protection?.text ?? "Touch ID or login password" }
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
    /// Touch ID (current enrolment only). When Touch ID cannot be used now, it refuses, unless
    /// `allowPassword` accepts the login password for the whole life of the key. Tests pass
    /// `userCheck: false`. The key is P-256, the type OpenSSH and the phone's checks accept.
    @discardableResult
    public func makeEnclaveKey(_ name: String, userCheck: Bool = true, allowPassword: Bool = false) throws -> DeskKey {
        guard SecureEnclave.isAvailable else { throw KeyError("This Mac has no Secure Enclave.") }
        var flags: SecAccessControlCreateFlags = [.privateKeyUsage]
        var protection: MacKeyProtection?
        if userCheck {
            var why: NSError?
            let usable = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &why)
            let p = try DeskKeyRules.macKeyProtection(touchIDUsable: usable, errorCode: why?.code, allowPassword: allowPassword)
            flags.insert(p == .touchID ? .biometryCurrentSet : .userPresence)
            protection = p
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
        return DeskKey(name: name, line: try SSHPublicKey(blob: blob).line(comment: "mac-se-\(name)"), source: .enclave, protection: protection)
    }

    /// Signs with a Mac Secure Enclave key. Touch ID shows here when the key needs it. To take
    /// the prompt away, invalidate `ctx` from another thread.
    public func enclaveSign(_ name: String, _ data: Data, reason: String, context ctx: LAContext = LAContext()) throws -> Data {
        let blob = try Data(contentsOf: enclaveURL(name))
        ctx.localizedReason = reason
        let k = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: ctx)
        return SSHSignature.ecdsaP256Blob(raw: try k.signature(for: data).rawRepresentation)
    }

    /// This Mac's device name on the relays, from the last pairing.
    public var device: String {
        let name = (try? String(contentsOf: dir.appendingPathComponent("device"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "mac-desk" : name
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
    /// After a pairing that could not be stored: asks the relay to remove this device again, but
    /// only when relays.json surely has no record of the relay. An older record still works after
    /// a new pairing, because the desk uses one transport key for all pairings.
    public func undoPairing(_ client: RelayClient) async {
        guard let now = try? relaysForWrite(), !now.contains(where: { $0.rk == client.relay.rk }) else { return }
        try? await client.removeDevice()
    }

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
        /// The relays in `failed` that took every key but one that another device holds.
        public var partly: Set<String> = []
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
    /// The failed PIN tries, shared with the approval cards.
    public var pinTries = YubiKeyPINTries.shared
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
        guard pinTries.mayTry else { throw Refusal(YubiKeyPINTries.limitText) }
        guard let err = pinTries.attempt({ loadYubiKey(pin, agentSocket) }) else { return }
        guard YubiKeyLoader.usedPIN(err) else {
            throw Refusal("The YubiKey did not load into the ssh-agent (\(err)). SE Sign did not change the YubiKey or the key list.")
        }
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
                    let client = RelayClient(relay: r, signer: t, session: session, useLocal: true)
                    if let held = try await send(lines, to: client) {
                        report.failed[r.name] = held + "; the other keys were sent"
                        report.partly.insert(r.name)
                        results[r.rk] = false
                    } else {
                        report.synced.append(r.name)
                        results[r.rk] = true
                    }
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

    /// Sends the key set to one relay. When another device holds one of the names or keys, it
    /// sends the set without that key: the relay takes all or nothing, and a key that the owner
    /// deleted must still leave the relay. Returns what the relay said about the keys left out.
    private func send(_ lines: [String: String], to client: RelayClient) async throws -> String? {
        var left = lines
        var held: [String] = []
        while true {
            do {
                try await client.updateKeys(left)
                return held.isEmpty ? nil : held.joined(separator: ", ")
            } catch let e as RelayError where e.status == 409 && !e.unsigned {
                guard left.count > 1, let name = DeskKeyRules.heldKeyName(in: e.description), left[name] != nil else { throw e }
                left[name] = nil
                held.append(e.description)
            }
        }
    }

    /// Forgets a paired relay on this Mac, and asks the relay to remove this device. The relay's
    /// answer does not matter for the first part. Returns the text for the owner.
    public func forget(_ relay: Relay) async throws -> String {
        var why: String?
        do {
            try await RelayClient(relay: relay, signer: try transport(), session: session, useLocal: true).removeDevice()
        } catch {
            why = "\(error)"
        }
        try store.updateRelays { $0.filter { $0.rk != relay.rk } }
        guard let why else { return "forgot \(relay.name). The relay removed this device." }
        let failed = "forgot \(relay.name), but the relay did not remove this device (\(why)). On the relay's machine, run: "
        if let device = relay.device {
            return failed + "sudo se-sign unpair '\(device.replacingOccurrences(of: "'", with: "'\\''"))'"
        }
        return failed + "sudo se-sign devices. Find this Mac in the list (its last pairing used the name \(store.device)), then run: sudo se-sign unpair <its name in the list>"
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

/// Is the owner at this Mac? This login session is on the screen and unlocked, and the keyboard
/// or mouse was used in the last 2 minutes.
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

    /// The device that macOS gives to the user whose session is on the screen. For tests.
    static var consolePath = "/dev/console"

    /// False while another user's session is on the screen (fast user switching). The lock state
    /// and the idle time below belong to the whole Mac, not to this session.
    public static func onConsole() -> Bool {
        var st = stat()
        return stat(consolePath, &st) == 0 && st.st_uid == getuid()
    }

    /// True when the owner can use this session: it is on the screen, and unlocked.
    public static func unlocked() -> Bool { onConsole() && !screenLocked() }

    public static func atDesk() -> Bool {
        unlocked() && (idleSeconds() ?? .infinity) < idleLimit
    }
}

/// Set from any thread: why a request ended on another device.
final class EndedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String?
    var value: String? { lock.lock(); defer { lock.unlock() }; return v }
    func set(_ s: String) { lock.lock(); v = s; lock.unlock() }
}

/// The Touch ID prompt of one card. `cancel` takes it away, from any thread.
final class TouchIDPrompt: @unchecked Sendable {
    private let lock = NSLock()
    private var context: LAContext?
    private var cancelled = false

    /// Before a signature. False: the request ended, so no prompt may show.
    func begin(_ c: LAContext) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if cancelled { return false }
        context = c
        return true
    }

    func end() { lock.lock(); context = nil; lock.unlock() }

    func cancel() {
        lock.lock()
        cancelled = true
        let c = context
        context = nil
        lock.unlock()
        c?.invalidate()
    }
}

/// Gives the screen to one card or notice at a time. The card that expires first goes first, and
/// a notice waits for every card.
actor CardTurn {
    private struct Waiter {
        let id: Int
        let expires: Date
        let isNotice: Bool
        let resume: CheckedContinuation<Void, Never>
    }

    private var busy = false
    private var next = 0
    private var waiters: [Waiter] = []

    /// Waits for the turn. The caller must call `release`. Returns true when it had to wait.
    @discardableResult
    func acquire(expires: Date, isNotice: Bool = false) async -> Bool {
        if !busy {
            busy = true
            return false
        }
        next += 1
        let id = next
        await withCheckedContinuation { waiters.append(Waiter(id: id, expires: expires, isNotice: isNotice, resume: $0)) }
        return true
    }

    func release() {
        // The turn passes straight to the next waiter: `busy` stays true.
        guard let i = waiters.indices.min(by: { a, b in
            let (x, y) = (waiters[a], waiters[b])
            if x.isNotice != y.isNotice { return y.isNotice }
            return (x.expires, x.id) < (y.expires, y.id)
        }) else {
            busy = false
            return
        }
        waiters.remove(at: i).resume.resume()
    }

    var cardWaits: Bool { waiters.contains { !$0.isNotice } }
}

/// One line of the desk's log. A request's line also says how it ended, so nobody has to read
/// that from the text: the text holds a title that the relay's machine chose.
public struct DeskEvent: Equatable, Sendable {
    public enum Outcome: Sendable {
        case approved
        /// Approved on another device.
        case approvedElsewhere
        case denied
        /// A check failed, so the desk denied it.
        case refused
        case failed
        /// The YubiKey is not here or not loaded.
        case keyMissing
        /// It ended in another way: expired, denied elsewhere, or no answer.
        case ended
    }

    public let line: String
    /// nil: not about one request (presence, a relay error, a key sync).
    public let outcome: Outcome?

    public init(_ line: String, _ outcome: Outcome? = nil) {
        self.line = line
        self.outcome = outcome
    }
}

/// Polls every paired relay, shows the cards, and signs.
///
/// Each relay has its own poll task, so a relay that does not answer never holds up another.
/// Each request has its own task too: it checks the request, and posts a denial at once. Only the
/// cards wait for each other (`CardTurn`). So an open card holds up no poll, presence report, or
/// denial. Every value that these tasks share is in `state`, behind `lock`. Set the public
/// variables before the first poll.
public final class DeskSigner: @unchecked Sendable {
    let store: DeskStore
    let agent: AgentClient
    let approver: DeskApprover
    let transport: TransportSigner
    let session: URLSession?
    private let turn = CardTurn()

    /// What the desk did with a request that a relay listed.
    private struct Seen {
        enum Phase { case waiting, active, done }
        let rk: String
        let first: Date
        let deadline: Date
        var phase = Phase.waiting
        var loggedFetchError = false
    }

    private struct State {
        /// By relay rk + request ID.
        var seen: [String: Seen] = [:]
        var polling = Set<String>()
        var syncing = false
        var events: [DeskEvent] = []
        var reachable: [String: Bool] = [:]
        var lastPresence: [String: (Bool, [String], Date)] = [:]
        /// A presence report that the relay refused: when to try again, and the error in the log.
        var presenceRefused: [String: (Date, String)] = [:]
        /// What the log last said about a relay whose polls fail, and when.
        var pollErrors: [String: (what: String, at: Date)] = [:]
        /// A relay that no route reached is not polled until then.
        var skipUntil: [String: Date] = [:]
        var skipFor: [String: TimeInterval] = [:]
        /// When the next retry of stale relays may run (`Relay.keysStale`).
        var nextStaleRetry = Date.distantPast
        var staleErrors: [String: String] = [:]
        /// Per relay: no notice of a refused request before this time.
        var nextNotice: [String: Date] = [:]
        var working = 0
    }

    private let lock = NSLock()
    private var state = State()

    private func locked<T>(_ body: (inout State) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body(&state)
    }

    public init(store: DeskStore, agent: AgentClient, approver: DeskApprover, transport: TransportSigner,
                session: URLSession? = nil) {
        self.store = store
        self.agent = agent
        self.approver = approver
        self.transport = transport
        self.session = session
    }

    /// For tests: replaces the USB check for a YubiKey.
    public var yubiKeyPlugged: () -> Bool = YubiKeyLoader.isPluggedIn
    /// For tests: replaces loading the YubiKey into the agent. Returns nil or the error.
    public var loadYubiKey: (_ pin: String, _ agentSocket: String) -> String? = YubiKeyLoader.load
    /// The failed PIN tries, shared with the window.
    public var pinTries = YubiKeyPINTries.shared

    /// How often an open card checks whether another device answered. Tests make it shorter.
    public var watchInterval: UInt64 = 2_000_000_000
    /// The first wait before an answer that did not reach the relay is sent again. It doubles, up
    /// to 4 seconds. Tests make it shorter.
    public var resendFirst: TimeInterval = 0.5

    /// For tests: replaces the real presence sensing.
    public var presenceProbe: () -> Bool = DeskPresence.atDesk
    /// For tests: replaces the check that this session is on the screen and unlocked.
    public var unlockedProbe: () -> Bool = DeskPresence.unlocked
    /// For tests: the Touch ID context for one signature.
    var makeContext: () -> LAContext = { LAContext() }
    /// For tests: replaces the signature with a Mac key.
    var enclaveSign: ((_ name: String, _ data: Data, _ reason: String, _ context: LAContext) throws -> Data)?

    /// Asked before the desk works on a request, and told when it works on none. While `begin`
    /// answers false (an update replaces the app), the desk starts no poll and shows no card. A
    /// poll alone does not hold the gate: a relay that does not answer would hold up an update.
    public var gate: (begin: () -> Bool, end: () -> Void) = ({ true }, {})

    /// The longest time a card stays up, whatever `expires` says.
    static let maxCardTime: TimeInterval = 300
    /// No card shows for a request with less time left than this.
    static let minCardTime: TimeInterval = 1
    /// How long a card that waited for its turn waits for the relay to say that it is still needed.
    static let checkTime: TimeInterval = 1
    /// The most requests of one relay that the desk works on at once.
    static let maxActivePerRelay = 16

    /// The first and longest wait before a relay that no route reached is polled again.
    /// Tests make them shorter.
    public var unreachableFirst: TimeInterval = 5
    public var unreachableMax: TimeInterval = 15
    /// How often the log repeats that the polls of a relay still fail for the same reason.
    /// Tests make it shorter.
    var pollErrorEvery: TimeInterval = 3600

    /// Runs work that blocks its thread (the agent, a card, Touch ID) off Swift's own threads:
    /// there are only a few of those, and the polls need them.
    private func blocking<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: work()) } }
    }

    private func log(_ line: String, _ outcome: DeskEvent.Outcome? = nil) {
        locked { $0.events.append(DeskEvent(line, outcome)) }
    }

    private func enterGate() -> Bool {
        locked { s in
            if s.working == 0 && !gate.begin() { return false }
            s.working += 1
            return true
        }
    }

    private func leaveGate() {
        locked { s in
            s.working -= 1
            if s.working == 0 { gate.end() }
        }
    }

    // MARK: Presence

    /// The agent's keys, or nil when it does not answer. The timeout is short: only a signature
    /// waits for a touch.
    private func agentKeys() -> Set<Data>? {
        let stamp = pinTries.stamp
        var lister = agent
        lister.timeout = 5
        guard let ids = try? lister.identities() else { return nil }
        let blobs = Set(ids.map(\.blob))
        let mine = store.keys.contains { !$0.isEnclave && blobs.contains($0.blob) }
        pinTries.saw(yubiKeyInAgent: mine || !DeskKeys.pick(from: ids).isEmpty, stamp: stamp)
        return blobs
    }

    /// The keys that can sign right now: YubiKey keys only while the YubiKey is in the agent,
    /// and the Mac's own keys only while the screen is unlocked.
    func availableKeys(unlocked: Bool) -> [String] {
        let inAgent = agentKeys() ?? []
        // A YubiKey that is plugged in but not loaded can still sign: the card asks for its PIN.
        let canLoad = yubiKeyPlugged() && !pinTries.exhausted
        return store.keys.filter { $0.isEnclave ? unlocked : (inAgent.contains($0.blob) || canLoad) }.map(\.name).sorted()
    }

    /// Reports presence when it changes, and at least every 10 seconds. Throws only when no route
    /// reached the relay.
    private func reportPresence(_ client: RelayClient, relay: Relay) async throws {
        let (active, keys) = await blocking { [self] in (presenceProbe(), availableKeys(unlocked: unlockedProbe())) }
        let last = locked { $0.lastPresence[relay.rk] }
        if let last, last.0 == active, last.1 == keys, Date().timeIntervalSince(last.2) < 10 { return }
        let refused = locked { $0.presenceRefused[relay.rk] }
        if let refused, refused.0 > Date() { return }
        do {
            try await client.presence(active: active, keys: keys)
            if last?.0 != active { log("\(relay.name): presence \(active ? "at the desk" : "away")") }
            locked {
                $0.lastPresence[relay.rk] = (active, keys, Date())
                $0.presenceRefused[relay.rk] = nil
            }
        } catch {
            if (error as? RelayError)?.unreachable == true { throw error }
            if refused?.1 != "\(error)" { log("\(relay.name): presence not sent (\(error))") }
            locked { $0.presenceRefused[relay.rk] = (Date().addingTimeInterval(10), "\(error)") }
        }
    }

    /// Sends the key set again to relays that did not take the last change, at most every 30 s.
    private func retryStaleKeys() async {
        let relays = store.relays
        let go: Bool = locked { s in
            guard !s.syncing, relays.contains(where: { $0.keysStale == true }), Date() >= s.nextStaleRetry else { return false }
            s.syncing = true
            return true
        }
        guard go else { return }
        let t = transport
        let report = await DeskKeyManager(store: store, agentSocket: agent.socketPath, transport: { t }, session: session)
            .sync(onlyStale: true)
        for name in report.synced { log("\(name): keys sent") }
        let before = locked { s in
            defer {
                s.syncing = false
                s.staleErrors = report.failed
                // Only the owner can solve a name that another device holds: try less often.
                let wait: TimeInterval = report.partly.count == report.failed.count && !report.failed.isEmpty ? 300 : 30
                s.nextStaleRetry = Date().addingTimeInterval(wait)
            }
            return s.staleErrors
        }
        for (name, why) in report.failed where before[name] != why { log("\(name): keys not sent (\(why))") }
    }

    // MARK: Polls

    /// What the desk did since the last call, and per relay rk whether its last poll reached it.
    /// A relay whose first poll has not ended is not in `reachable`.
    public func takeResults() -> (events: [DeskEvent], reachable: [String: Bool]) {
        locked { s in
            defer { s.events = [] }
            return (s.events, s.reachable)
        }
    }

    /// Starts a poll of every relay that is due, and returns at once. A relay whose last poll
    /// still runs is left alone. The desk calls this every 2 seconds.
    public func startPolls() {
        guard enterGate() else { return }
        defer { leaveGate() }
        Task { await retryStaleKeys() }
        _ = startRelayPolls()
    }

    /// One pass over every relay, up to the end of each request it found. Returns the log lines.
    /// For tests: the desk itself uses startPolls and takeResults.
    public func pollOnce() async -> [String] {
        await retryStaleKeys()
        for poll in startRelayPolls() {
            for request in await poll.value { await request.value }
        }
        return takeResults().events.map(\.line)
    }

    /// One task for each relay. Its value: one task for each new request.
    private func startRelayPolls() -> [Task<[Task<Void, Never>], Never>] {
        guard enterGate() else { return [] }
        defer { leaveGate() }
        let relays = store.relays
        let now = Date()
        let due: [Relay] = locked { s in
            let rks = Set(relays.map(\.rk))
            s.reachable = s.reachable.filter { rks.contains($0.key) }
            s.pollErrors = s.pollErrors.filter { rks.contains($0.key) }
            return relays.filter { r in
                if let until = s.skipUntil[r.rk], until > now { return false }
                return s.polling.insert(r.rk).inserted
            }
        }
        return due.map { relay in
            Task {
                let requests = await self.poll(relay)
                self.locked { _ = $0.polling.remove(relay.rk) }
                return requests
            }
        }
    }

    private func poll(_ relay: Relay) async -> [Task<Void, Never>] {
        let client = RelayClient(relay: relay, signer: transport, session: session, useLocal: true)
        let pending: [SignRequest]
        do {
            // When no route answers the report, do not wait for a second timeout.
            try await reportPresence(client, relay: relay)
            pending = try await client.pending()
        } catch {
            let unreachable = (error as? RelayError)?.unreachable == true
            locked { s in
                s.reachable[relay.rk] = false
                // A relay can be off for days. The text of a network error changes between tries.
                let what = unreachable ? "unreachable" : "\(error)", now = Date()
                let last = s.pollErrors[relay.rk]
                if last?.what != what || now.timeIntervalSince(last?.at ?? now) >= pollErrorEvery {
                    s.pollErrors[relay.rk] = (what, now)
                    s.events.append(DeskEvent("\(relay.name): \(error)"))
                }
                // No route answered at all: wait before the next try.
                guard unreachable else { return }
                let wait = min(s.skipFor[relay.rk].map { $0 * 2 } ?? unreachableFirst, unreachableMax)
                s.skipFor[relay.rk] = wait
                s.skipUntil[relay.rk] = Date().addingTimeInterval(wait)
            }
            return []
        }
        var tasks: [Task<Void, Never>] = []
        for (r, seen) in take(pending, relay: relay) {
            guard enterGate() else {
                // An update started meanwhile. If it fails, the next poll takes the request.
                locked { $0.seen[relay.rk + r.id]?.phase = .waiting }
                continue
            }
            tasks.append(Task {
                let end = await self.handle(r, seen: seen, relay: relay, client: client)
                self.finish(r, relay: relay, end)
                self.leaveGate()
            })
        }
        return tasks
    }

    /// Marks the poll as good, and returns the requests to work on now: the new ones, and those
    /// whose fetch failed before.
    private func take(_ pending: [SignRequest], relay: Relay) -> [(SignRequest, Seen)] {
        locked { s in
            s.reachable[relay.rk] = true
            if s.pollErrors.removeValue(forKey: relay.rk) != nil {
                s.events.append(DeskEvent("\(relay.name): the relay answers again"))
            }
            s.skipFor[relay.rk] = nil
            s.skipUntil[relay.rk] = nil
            let now = Date()
            let listed = Set(pending.map { relay.rk + $0.id })
            // Forget a request when its time is over and the relay does not list it any more.
            s.seen = s.seen.filter { k, v in
                v.rk != relay.rk || v.phase == .active || listed.contains(k) || now < v.deadline.addingTimeInterval(60)
            }
            var active = s.seen.values.filter { $0.rk == relay.rk && $0.phase == .active }.count
            var out: [(SignRequest, Seen)] = []
            for r in pending {
                let k = relay.rk + r.id
                // The time left counts from the first sight, by this Mac's clock only: the
                // clocks of the Mac and the relay can differ by more than the time a request has.
                // The relay may end the request earlier. The card's watcher sees that.
                let window = min(max(0, TimeInterval(r.expires) - TimeInterval(r.created)), Self.maxCardTime)
                var v = s.seen[k] ?? Seen(rk: relay.rk, first: now, deadline: now.addingTimeInterval(window))
                guard v.phase == .waiting, active < Self.maxActivePerRelay else { continue }
                active += 1
                v.phase = .active
                s.seen[k] = v
                out.append((r, v))
            }
            return out
        }
    }

    // MARK: One request

    private enum End {
        /// The request could not be read. The next poll tries again.
        case retry(String)
        case done(DeskEvent)
    }

    private func finish(_ r: SignRequest, relay: Relay, _ end: End) {
        locked { s in
            let k = relay.rk + r.id
            switch end {
            case .done(let e):
                s.seen[k]?.phase = .done
                s.events.append(e)
            case .retry(let line):
                s.seen[k]?.phase = .waiting
                if s.seen[k]?.loggedFetchError == false {
                    s.seen[k]?.loggedFetchError = true
                    s.events.append(DeskEvent(line, .failed))
                }
            }
        }
    }

    var context: CheckContext {
        var blobs: [String: Data] = [:]
        for k in store.keys { blobs[k.name] = k.blob }
        return CheckContext(keyBlobs: blobs, hostPins: store.pins)
    }

    /// The checks, plus what this Mac's known_hosts says about a login host. Sets what the card's
    /// "Trust as" does when `offer` is true: then the caller holds the card turn.
    private func review(_ r: SignRequest, seen: Seen, relay: Relay, offer: Bool) -> Review {
        let check: () -> Review = { [self] in
            var c = context
            // The relay's clock, from the time it made the request (see `take`).
            c.now = Date(timeIntervalSince1970: TimeInterval(r.created) + Date().timeIntervalSince(seen.first))
            return Checks.review(r, relay: relay, context: c)
        }
        var review = check()
        // The key as the host sent it, and the plain key of a host certificate. A blob that SE Sign
        // cannot read still has the first one.
        let prints = Set((r.binds ?? []).compactMap { Data(base64Encoded: $0.hostKey) }.flatMap {
            [KnownHosts.fingerprint($0), (try? SSHPublicKey.hostKey(blob: $0))?.key.fingerprint].compactMap { $0 }
        })
        if prints.contains(where: KnownHosts.isRevoked) {
            review.suggestedHostName = nil
            review.rows.insert(.init("exclamationmark.octagon.fill", "Revoked", "known_hosts on this Mac marks this host key as revoked", .danger),
                               at: min(2, review.rows.count))
            if offer { approver.offerTrust(nil) }
            return review
        }
        guard let fp = review.unknownHostKey else {
            if offer { approver.offerTrust(nil) }
            return review
        }
        // An unknown login host: name it from this Mac's known_hosts, and let the card trust it.
        let known = KnownHosts.names(for: fp)
        if !known.isEmpty {
            // The name typed in the ssh command comes first; known_hosts may hold only addresses.
            // Never suggest a name that another pinned host key already has.
            review.suggestedHostName = review.suggestedHostName ?? known.first { !context.hostNameInUse($0) }
            review.rows.insert(.init("checkmark.circle", "ssh knows", known.prefix(4).joined(separator: ", ")),
                               at: min(2, review.rows.count))
        }
        if offer {
            approver.offerTrust { [store] name in
                let saved: Void? = try? store.updatePins { pins in
                    var p = pins
                    p[fp] = name
                    return p
                }
                return saved == nil ? nil : check()
            }
        }
        return review
    }

    private func handle(_ r: SignRequest, seen: Seen, relay: Relay, client: RelayClient) async -> End {
        // Fetch again, so the signed response for this exact id is what gets checked.
        let fresh: SignRequest
        do {
            fresh = try await client.fetch(r.id).request()
        } catch let e as RelayError where e.status == 404 && !e.unsigned {
            return .done(DeskEvent("\(relay.name) \(r.id): ended before the desk read it", .ended))
        } catch {
            return .retry("\(relay.name) \(r.id): fetch failed (\(error)), trying again")
        }
        guard fresh.id == r.id else { return .done(DeskEvent("\(relay.name) \(r.id): fetch failed (another request came back)", .failed)) }
        let review = review(fresh, seen: seen, relay: relay, offer: false)
        let tag = "\(relay.name) \(review.kindLabel.lowercased()) \"\(review.title)\""
        guard review.status == .approvable else {
            if case .refused(let why) = review.status {
                // The denial first: the client waits for it, not for the owner to read a notice.
                let end = await deny(fresh.id, client: client, seen: seen, line: "\(tag): refused (\(why))", .refused)
                notify(review, reason: why, relay: relay)
                return end
            }
            return .done(DeskEvent("\(tag): not pending", .ended))
        }
        guard let key = store.keys.first(where: { $0.name == fresh.key }), let data = Data(base64Encoded: fresh.data) else {
            return .done(DeskEvent("\(tag): failed (no such key)", .failed))
        }
        // A YubiKey request that no card can solve fails at once.
        if !key.isEnclave, let why = await blocking({ self.missing(key) }) {
            return await giveUp(fresh, review: review, relay: relay, client: client, seen: seen,
                                line: "\(tag): \(why.line)", reason: why.reason)
        }

        let waited = await turn.acquire(expires: seen.deadline)
        let end = await showCard(fresh, data: data, key: key, seen: seen, relay: relay, client: client, waited: waited)
        await turn.release()

        switch end {
        case .signed(let sig, let note):
            switch await deliver(fresh.id, approve: true, signature: sig, client: client, deadline: seen.deadline) {
            case .done(let after): return .done(DeskEvent("\(tag): \(after.state)\(note)", after.state == "approved" ? .approved : .ended))
            case .ended(let why): return .done(ended(tag, why))
            case .failed(let why): return .done(DeskEvent("\(tag): failed (\(why))", .failed))
            }
        case .denied: return await deny(fresh.id, client: client, seen: seen, line: "\(tag): denied", .denied)
        case .timedOut: return .done(DeskEvent("\(tag): no answer at the desk", .ended))
        case .ended(let why): return .done(ended(tag, why))
        case .noMorePINs:
            return await giveUp(fresh, review: review, relay: relay, client: client, seen: seen,
                                line: "\(tag): YubiKey not loaded", reason: YubiKeyPINTries.limitText)
        }
    }

    private func ended(_ tag: String, _ why: String) -> DeskEvent {
        DeskEvent("\(tag): \(why)", why.hasPrefix("approved") ? .approvedElsewhere : .ended)
    }

    /// Why no card can help with a request for this YubiKey key, or nil.
    private func missing(_ key: DeskStore.DeskKey) -> (line: String, reason: String)? {
        // An agent that does not answer now can answer later: show the card.
        guard let inAgent = agentKeys(), !inAgent.contains(key.blob) else { return nil }
        guard yubiKeyPlugged() else {
            return ("YubiKey missing", "the YubiKey for \(key.name) is not in the ssh-agent (plug it in, then add it with ssh-add -s <PKCS#11 library>)")
        }
        return pinTries.exhausted ? ("YubiKey not loaded", YubiKeyPINTries.limitText) : nil
    }

    /// The YubiKey cannot sign. A request that other devices got too is left to them. Any other
    /// is denied, so that the client does not wait.
    private func giveUp(_ r: SignRequest, review: Review, relay: Relay, client: RelayClient, seen: Seen,
                        line: String, reason: String) async -> End {
        if let others = r.others, !others.isEmpty {
            return .done(DeskEvent("\(line), left to \(others.map { ShownText.clean($0) }.joined(separator: ", "))", .keyMissing))
        }
        let end = await deny(r.id, client: client, seen: seen, line: line, .keyMissing)
        notify(review, reason: reason, relay: relay)
        return end
    }

    private func deny(_ id: String, client: RelayClient, seen: Seen, line: String, _ outcome: DeskEvent.Outcome) async -> End {
        switch await deliver(id, approve: false, client: client, deadline: seen.deadline) {
        case .done: return .done(DeskEvent(line, outcome))
        case .ended(let why): return .done(DeskEvent("\(line), but it had ended (\(why))", .ended))
        case .failed(let why): return .done(DeskEvent("\(line), but the relay did not take the denial (\(why))", .failed))
        }
    }

    private enum Delivery {
        case done(SignRequest)
        /// The request was over before this answer.
        case ended(String)
        case failed(String)
    }

    /// Posts an answer, and sends the same answer again until the relay takes it or the request's
    /// time is over. So one lost packet does not cost the owner a second approval.
    private func deliver(_ id: String, approve: Bool, signature: Data? = nil, client: RelayClient, deadline: Date) async -> Delivery {
        var wait = resendFirst
        while true {
            let error: Error
            do {
                return .done(try await client.answer(id, approve: approve, signature: signature))
            } catch let e as RelayError {
                if e.status == 409, !e.unsigned, let now = e.current {
                    // An earlier try got through, and its reply was lost. A request that another
                    // device approved is "failed" here, so "approved" can only be this answer.
                    return now.state == (approve ? "approved" : "denied") ? .done(now) : .ended(now.result ?? now.state)
                }
                // Any other signed answer is the relay's last word, but for a fault on its side.
                let again = e.unreachable || e.unsigned || e.status == 429 || (e.status ?? 0) >= 500
                guard again else { return .failed("\(e)") }
                error = e
            } catch {
                return .failed("\(error)")
            }
            guard Date().addingTimeInterval(wait) < deadline else { return .failed("\(error)") }
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            wait = min(wait * 2, 4)
        }
    }

    /// Shows the notice of a refused request, without making anything wait for it: a card closes
    /// it, and a relay gets one notice a minute. The log has every refused request.
    private func notify(_ review: Review, reason: String, relay: Relay) {
        let show: Bool = locked { s in
            guard Date() >= s.nextNotice[relay.rk] ?? .distantPast else { return false }
            s.nextNotice[relay.rk] = Date().addingTimeInterval(60)
            return true
        }
        guard show else { return }
        Task { [self] in
            await turn.acquire(expires: .distantFuture, isNotice: true)
            let closer = Task {
                while !Task.isCancelled {
                    if await turn.cardWaits { approver.dismiss() }
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            await blocking { self.approver.tellRefused(review, reason: reason) }
            closer.cancel()
            await closer.value
            await turn.release()
        }
    }

    // MARK: The card

    private enum CardEnd {
        /// The signature, and a note for the log.
        case signed(Data, String)
        case denied
        case timedOut
        case ended(String)
        case noMorePINs
    }

    /// Shows the card and signs. The caller holds the card turn. While the card or a Touch ID
    /// prompt is up, a watcher closes it when the request ends elsewhere, and a timer closes it at
    /// the deadline.
    private func showCard(_ r: SignRequest, data: Data, key: DeskStore.DeskKey, seen: Seen, relay: Relay,
                          client: RelayClient, waited: Bool) async -> CardEnd {
        // Another card was up before this one: the request may be over. Every other card waits
        // now, so a relay that does not answer costs no time after the deadline, and 1 s before it.
        guard seen.deadline.timeIntervalSinceNow > Self.minCardTime else { return .timedOut }
        if waited, let why = await endedNow(r.id, client: client, within: Self.checkTime) { return .ended(why) }
        let ended = EndedFlag(), prompt = TouchIDPrompt()
        let watcher = Task { [approver, watchInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: watchInterval)
                if Task.isCancelled { return }
                if ended.value == nil, let why = await self.endedNow(r.id, client: client) { ended.set(why) }
                guard ended.value != nil, !Task.isCancelled else { continue }
                prompt.cancel()
                approver.dismiss()
            }
        }
        // Not part of the watcher: a relay that does not answer can hold a call for a long time.
        // The clocks of the card's own timeout and of one long sleep stop while the Mac sleeps. So
        // this looks at the time of day again and again, and closes a card that is still up.
        let timer = Task { [approver, watchInterval] in
            while !Task.isCancelled {
                let left = max(0, seen.deadline.timeIntervalSinceNow)
                try? await Task.sleep(nanoseconds: left > 0 ? min(watchInterval, UInt64(left * 1_000_000_000)) : watchInterval)
                guard !Task.isCancelled, Date() >= seen.deadline else { continue }
                prompt.cancel()
                approver.dismiss()
            }
        }
        let end = await askAndSign(r, data: data, key: key, seen: seen, relay: relay, ended: ended, prompt: prompt)
        watcher.cancel()
        timer.cancel()
        // A late dismiss() must not close the next card.
        await watcher.value
        await timer.value
        return ended.value.map { .ended($0) } ?? end
    }

    /// Why the request is over, or nil while it is pending or the relay does not say.
    private func endedNow(_ id: String, client: RelayClient) async -> String? {
        do {
            let now = try await client.fetch(id).request()
            return now.state == "pending" ? nil : now.result ?? now.state
        } catch {
            guard let e = error as? RelayError, e.status == 404, !e.unsigned else { return nil }
            return "ended"
        }
    }

    /// The same, but nil when the relay did not answer in time.
    private func endedNow(_ id: String, client: RelayClient, within seconds: TimeInterval) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask { await self.endedNow(id, client: client) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// One round for each action of the owner: a card, or a card with a PIN field, then the
    /// signature. When a signature fails, the card comes back and says why. Nothing is tried
    /// again without a new Approve.
    private func askAndSign(_ r: SignRequest, data: Data, key: DeskStore.DeskKey, seen: Seen, relay: Relay,
                            ended: EndedFlag, prompt: TouchIDPrompt) async -> CardEnd {
        // Not nil: the next card asks for the PIN.
        var pinNote: String?
        if !key.isEnclave, let inAgent = await blocking({ self.agentKeys() }), !inAgent.contains(key.blob) {
            pinNote = "The YubiKey is not loaded. Enter its PIN to load it and approve."
            let failed = pinTries.failed
            if failed > 0 {
                pinNote = "That did not work before: \(failed) wrong PIN \(failed == 1 ? "try" : "tries"). The YubiKey locks after 3 wrong PINs. Enter its PIN to load it and approve."
            }
        }
        var problem: String?
        while ended.value == nil {
            if pinNote != nil, !pinTries.mayTry {
                // Another PIN is on its way to the YubiKey (from the window). It can be the right one.
                while !pinTries.mayTry, !pinTries.exhausted {
                    guard ended.value == nil, seen.deadline.timeIntervalSinceNow > Self.minCardTime else { return .timedOut }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                if await blocking({ self.agentKeys() })?.contains(key.blob) == true { pinNote = nil }
            }
            let left = seen.deadline.timeIntervalSinceNow - Self.minCardTime
            guard left > 0 else { return .timedOut }
            var review = review(r, seen: seen, relay: relay, offer: true)
            if let problem {
                review.rows.insert(.init("exclamationmark.triangle.fill", "Not signed", problem, .warning), at: 0)
            }
            let card = review
            var loaded = false
            if let note = pinNote {
                guard pinTries.mayTry else { return .noMorePINs }
                switch await blocking({ self.approver.askPIN(card, request: r, timeout: left, note: note) }) {
                case .denied: return .denied
                case .timedOut: return .timedOut
                case .pin(let pin):
                    // The request ended while the owner typed: do not spend a PIN try on it.
                    if ended.value != nil { return .timedOut }
                    if let err = await blocking({ self.pinTries.attempt { self.loadYubiKey(pin, self.agent.socketPath) } }) {
                        pinNote = "That did not work (\(err))."
                            + (YubiKeyLoader.usedPIN(err) ? " Check the PIN: the YubiKey locks after 3 wrong PINs." : "")
                        continue
                    }
                    pinNote = nil
                    loaded = true
                }
            } else {
                switch await blocking({ self.approver.ask(card, request: r, timeout: left) }) {
                case .denied: return .denied
                case .timedOut: return .timedOut
                case .approved: break
                }
            }
            if ended.value != nil { break }
            let duration = approver.pickedDuration() ?? card.durations.first
            // The YubiKey signs after a touch, or the Mac's Secure Enclave after Touch ID.
            let signed = await blocking {
                Result { try self.signature(r, data: data, key: key, review: card, relay: relay, duration: duration, prompt: prompt) }
            }
            switch signed {
            case .success(let sig):
                let time = card.durations.isEmpty ? "" : duration.map { " for \(Review.durationLabel($0))" } ?? ""
                return .signed(sig, time + (loaded ? " (YubiKey loaded)" : ""))
            case .failure(let error):
                problem = "\(error)"
                // A YubiKey that forgot its PIN (it was unplugged) refuses to sign. Loading it
                // with the PIN fixes that. A missed touch fails the same way: loading does no harm.
                if !key.isEnclave, !loaded, pinTries.mayTry, yubiKeyPlugged() {
                    problem = nil
                    pinNote = "The YubiKey did not sign. If it forgot its PIN, enter the PIN to reload it, then touch it."
                }
            }
        }
        return .timedOut
    }

    /// What Approve sends: a signature over `data`, or for a certificate method (`yk-ca`) the
    /// certificate for the time picked on the card, signed by the same key.
    private func signature(_ r: SignRequest, data: Data, key: DeskStore.DeskKey, review: Review, relay: Relay,
                           duration: Int?, prompt: TouchIDPrompt) throws -> Data {
        let sign: (Data) throws -> Data = { [self] bytes in
            guard key.isEnclave else { return try agent.sign(key: key.blob, data: bytes) }
            let ctx = makeContext()
            guard prompt.begin(ctx) else { throw KeyError("The request ended.") }
            defer { prompt.end() }
            let reason = "approve \(review.kindLabel.lowercased()): \(review.title)"
            if let enclaveSign { return try enclaveSign(key.name, bytes, reason, ctx) }
            return try store.enclaveSign(key.name, bytes, reason: reason, context: ctx)
        }
        guard let ca = Checks.check(for: key.name) as? SSHCertCheck else { return try sign(data) }
        return try ca.certificate(request: r, data: data, relayName: relay.name, duration: duration, caKey: key.blob, sign: sign)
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

    public func ask(_ review: Review, request: SignRequest, timeout: TimeInterval) -> DeskAnswer {
        // Deny is the cancel button, so it ends the dialog with error -128.
        let script = """
        on run argv
          try
            set r to display dialog (item 1 of argv) with title "SE Sign Desk" buttons {"Deny", "Approve"} \
        default button "Deny" cancel button "Deny" \(iconClause(3, fallback: "caution")) giving up after (item 2 of argv as integer)
          on error number -128
            return "Deny"
          end try
          if gave up of r then return "timeout"
          return button returned of r
        end run
        """
        let how = request.key.hasPrefix("mac-") ? "Approve, then use Touch ID." : "Approve, then touch the YubiKey."
        switch run(script, [Self.text(review) + "\n\n" + how, String(Int(timeout)), iconPath ?? ""]) {
        case "Approve": return .approved
        case "Deny": return .denied
        default: return .timedOut // It gave up, or the dialog could not show.
        }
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
