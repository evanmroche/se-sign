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
    /// An explicit Approve, or Try again.
    case approved
    /// Unlock and approve, with the PIN.
    case pin(String)
    /// An explicit Deny: the button or a key. It ends the request everywhere.
    case denied
    /// No answer in time, or `dismiss`. The desk then posts nothing.
    case timedOut
}

/// The card of one request, as DeskSigner wants it on the screen.
public struct DeskCard {
    public var request: SignRequest
    public var review: Review
    public var relay: String
    public var phase: RequestPhase
    /// By this Mac's clock.
    public var deadline: Date
    /// What the owner uses to sign.
    public var signsWith = RequestPhase.Waiting.yubiKey
    /// Why the last try did not sign, when the card asks again.
    public var notSigned: SignTrouble?
    /// The time that the owner picked, once a signature exists or is being made.
    public var picked: Int?
    /// The end time in the certificate that was signed.
    public var accessUntil: Date?
    /// The ID of the commit or tag with the signature of this Mac.
    public var signedID: String?
    public var deniedMinutesAgo: Int?
    public var requestNumber = 1
    /// The other keys that the owner trusts: fingerprint to name.
    public var pins: [String: String] = [:]
    /// Trusts the unknown host key under a name, and returns the review checked again.
    public var trust: ((String) throws -> Review)?

    public init(request: SignRequest, review: Review, relay: String, phase: RequestPhase, deadline: Date) {
        self.request = request
        self.review = review
        self.relay = relay
        self.phase = phase
        self.deadline = deadline
    }
}

/// The card on the screen. DeskSigner asks for one card at a time.
public protocol DeskApprover {
    /// Asks the owner, on the panel that this request has already, or on a new one. Blocks its thread
    /// until the answer, `dismiss`, or the deadline. The panel then stays as it is.
    func ask(_ card: DeskCard) -> DeskAnswer
    /// Shows how it goes after the answer, on the panel of this request. With no such panel it does
    /// nothing. `press` gets the buttons of that phase. The panel closes itself some time after an end.
    func show(_ card: DeskCard, press: @escaping (CardModel.Button.Action) -> Void)
    /// Ends the question on the screen with no answer. Called from any thread, and possibly more
    /// than once.
    func dismiss()
    /// How many other requests wait.
    func othersWait(_ count: Int)
    /// The time picked on the last card, for methods that offer one. nil: the method's first time.
    func pickedDuration() -> Int?
}

public extension DeskApprover {
    func show(_ card: DeskCard, press: @escaping (CardModel.Button.Action) -> Void) {}
    func dismiss() {}
    func othersWait(_ count: Int) {}
    func pickedDuration() -> Int? { nil }
}

/// A request that waits for an answer at this Mac.
public struct DeskWaiting: Equatable, Sendable {
    public var id: String
    public var relay: String
    /// What it does, on one line.
    public var act: String
    public var kind: RequestKind
    public var level: RiskLevel
    /// What is unusual, in our own words.
    public var note: String?
    public var expires: Date

    init(_ r: SignRequest, _ v: Review, relay: Relay, expires: Date) {
        id = relay.rk + r.id
        self.relay = relay.name
        act = CardText.oneLine(v)
        kind = v.kind
        level = RiskLevel.of(v)
        note = Notice.all(v, picked: nil).first.map {
            let fact = CardText.notice($0, relay: relay.name, kind: v.kind, .mac).fact
            return fact.prefix(1).lowercased() + fact.dropFirst()
        }
        self.expires = expires
    }
}

/// Loads the YubiKey into the macOS ssh-agent with the steps of yk-load
/// (https://github.com/evanmroche/yk-load): `ssh-add -e`, then `ssh-add -s <PKCS#11 library>`.
/// The PIN goes to ssh-add's askpass helper through a pipe, never through arguments, the
/// environment, or a file. The helper is agent-sign-desk itself, run with AGENT_SIGN_ASKPASS=1.
public enum YubiKeyLoader {
    /// The PKCS#11 library. The macOS ssh-agent refuses one under /opt/homebrew, so the default is
    /// the copy in /usr/local/lib. $AGENT_SIGN_PKCS11 overrides it.
    public static var provider: String {
        ProcessInfo.processInfo.environment["AGENT_SIGN_PKCS11"] ?? "/usr/local/lib/libykcs11.dylib"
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

    /// What the card says about an error from `load`, or from a try that was not made.
    static func step(after error: String) -> PINStep {
        guard !usedPIN(error) else { return .wrong }
        let why = error.dropFirst(notTried.count), noLibrary = "no PKCS#11 library at "
        if why.hasPrefix("a YubiKey PIN has") { return .notAPIN }
        if why.hasPrefix(noLibrary) { return .noLibrary(path: String(why.dropFirst(noLibrary.count))) }
        if why.hasPrefix("another PIN try") { return .stillRunning }
        return why == YubiKeyPINTries.limitText ? .blocked : .agentUnreachable
    }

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
        env["AGENT_SIGN_ASKPASS"] = "1"
        let r = YubiKeyManager.execute(sshAdd, ["-s", provider], env: env, stdin: Data((pin + "\n").utf8), timeout: loadTimeout)
        if r.code == 0 { return nil }
        if r.timedOut { return "ssh-add timed out" }
        let msg = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let noAgent = msg.contains("connection to your authentication agent") || msg.contains("Error connecting to agent")
        return (r.inputTaken && !noAgent ? "" : notTried) + (msg.isEmpty ? "ssh-add failed (\(r.code))" : msg)
    }
}

/// Counts failed PIN tries since the last success, for the whole process: the approval cards and
/// the window share `shared`. A YubiKey locks its PIN after 3 wrong ones in a row, so Agent Sign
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
    /// True when the last tries failed, so that Agent Sign takes no more PINs. A load that still
    /// runs does not count: its PIN can be right.
    var exhausted: Bool { locked { failures >= YubiKeyLoader.maxTries } }
    /// True while one more PIN cannot lock the YubiKey, even if the loads that run now fail.
    public var mayTry: Bool { locked { failures + running < YubiKeyLoader.maxTries } }

    /// Why Agent Sign takes no more PINs.
    static var limitText: String {
        "\(YubiKeyLoader.maxTries) PIN tries failed. Agent Sign does not try again, because the YubiKey locks after 3 wrong PINs. Load the YubiKey yourself: run yk-load, or: ssh-add -s \(YubiKeyLoader.provider)"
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

    /// The first file that is there and cannot be read, as the owner writes its path.
    static func unread() -> String? {
        files.first { FileManager.default.fileExists(atPath: $0) && (try? Data(contentsOf: URL(fileURLWithPath: $0))) == nil }.map(short)
    }

    private static func short(_ path: String) -> String {
        path.hasPrefix(NSHomeDirectory() + "/") ? "~" + path.dropFirst(NSHomeDirectory().count) : path
    }

    /// The fields of every line of the files. ssh reads bytes, so one that is no UTF-8 costs no line.
    private static func lines(_ files: [String] = files) -> [[Substring]] {
        files.compactMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.map { String(decoding: $0, as: UTF8.self) }
            .flatMap { $0.split(whereSeparator: \.isNewline) }
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }) }
    }

    /// The fingerprint of any key blob, also of a type that Agent Sign does not read.
    static func fingerprint(_ blob: Data) -> String {
        "SHA256:" + Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// True when a line marks this key as @revoked. ssh refuses such a key. The host names on
    /// the line do not matter here: a key that is revoked for one host is not trusted for another.
    public static func isRevoked(_ fingerprint: String) -> Bool { revokedIn(fingerprint) != nil }

    /// The file with that line, as the owner writes its path.
    static func revokedIn(_ fingerprint: String) -> String? {
        files.first { file in
            lines([file]).contains { parts in
                guard parts.count >= 4, parts[0] == "@revoked", let blob = Data(base64Encoded: String(parts[3])) else { return false }
                return Self.fingerprint(blob) == fingerprint
            }
        }.map(short)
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

/// Files under ~/.config/agent-sign/desk (or $AGENT_SIGN_DESK_HOME for tests).
public struct DeskStore {
    /// Where a desk key's private half lives.
    public enum Source: String, Codable, Sendable {
        /// A YubiKey (or any key) in the owner's ssh-agent. Signing needs a touch.
        case agent
        /// The Mac's own Secure Enclave, guarded by `protection`. Kept as an encrypted blob that only
        /// this Mac's Secure Enclave can load, so it cannot be exported.
        case enclave
    }

    public struct DeskKey: Codable, Equatable, Sendable {
        public var name: String
        public var line: String
        public var source: Source?
        /// What guards a Mac Secure Enclave key. nil for a YubiKey key, and in files from before.
        public var protection: MacKeyProtection?
        /// `Biometry.state` when the key last worked. nil: not known.
        public var biometry: String?
        public init(name: String, line: String, source: Source = .agent, protection: MacKeyProtection? = nil, biometry: String? = nil) {
            self.name = name
            self.line = line
            self.source = source
            self.protection = protection
            self.biometry = biometry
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
        } else if let h = ProcessInfo.processInfo.environment["AGENT_SIGN_DESK_HOME"] {
            self.dir = URL(fileURLWithPath: h)
        } else {
            self.dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agent-sign/desk")
        }
        try? FileManager.default.createDirectory(at: self.dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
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
            throw DeskKeyRules.Refusal("\(url.path) cannot be read (\(error)). Agent Sign does not write over it. Fix or move the file, then try again.",
                                       CardText.Keys.cannotReadFiles(url.path))
        }
    }

    /// Runs `body` while this process holds an advisory lock (flock) on store.lock in the desk
    /// folder. The CLI and the window take it around each read-modify-write of keys.json,
    /// relays.json, pins.json, and desk-state.json, so neither loses the other's change. Never nest it: a second
    /// lock in the same process waits for the first.
    public func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileLock.with(dir.appendingPathComponent("store.lock"), body)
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

    /// Under the lock: changes the trusted hosts. pins.json has only the names, as in every version.
    /// The facts are in pins-info.json. The names count: facts that cannot be read start again.
    @discardableResult
    public func updateHosts<T>(_ change: (inout TrustedHosts) throws -> T) throws -> T {
        try withLock {
            let old = TrustedHosts(names: try loadForWrite("pins.json", empty: [:]), facts: facts)
            var new = old
            let out = try change(&new)
            if new.names != old.names { try savePins(new.names) }
            if new.facts != old.facts { try save("pins-info.json", new.facts) }
            return out
        }
    }

    /// Under the lock: changes desk-state.json.
    public func updateData(_ change: (inout DeskData) -> Void) throws {
        try withLock {
            let old = data
            var new = old
            change(&new)
            if new != old { try save("desk-state.json", new) }
        }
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
        var protection: MacKeyProtection?, biometry: String?
        if userCheck {
            var why: NSError?
            let usable = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &why)
            let p = try DeskKeyRules.macKeyProtection(touchIDUsable: usable, errorCode: why?.code, allowPassword: allowPassword)
            flags.insert(p == .touchID ? .biometryCurrentSet : .userPresence)
            protection = p
            if p == .touchID { biometry = Biometry.state }
        }
        var err: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, flags, &err) else {
            throw KeyError(err, or: "The access rule for the key was not made.")
        }
        let url = enclaveURL(name)
        // Never over another key's blob: that would destroy the key for good.
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw KeyError("\(url.path) already exists. Agent Sign does not write over a key file. Use another name, or delete that key first.")
        }
        let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
        try k.dataRepresentation.write(to: url, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        let blob = SSHSignature.p256PublicKeyBlob(x963: k.publicKey.x963Representation)
        return DeskKey(name: name, line: try SSHPublicKey(blob: blob).line(comment: "mac-se-\(name)"), source: .enclave, protection: protection, biometry: biometry)
    }

    /// Signs with a Mac Secure Enclave key. Touch ID shows here when the key needs it. To take
    /// the prompt away, invalidate `ctx` from another thread.
    public func enclaveSign(_ name: String, _ data: Data, reason: String, context ctx: LAContext = LAContext()) throws -> Data {
        do {
            let blob = try Data(contentsOf: enclaveURL(name))
            ctx.localizedReason = reason
            let k = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: ctx)
            return SSHSignature.ecdsaP256Blob(raw: try k.signature(for: data).rawRepresentation)
        } catch {
            var e = KeyError(system: error)
            if !e.canceled { e.trouble = Self.signTrouble(error as NSError, biometry: Keys.biometryProblem()) }
            throw e
        }
    }

    /// The cause of a failed signature with a Mac key. A closed lid or a locked screen is no lost setup.
    static func signTrouble(_ e: NSError, biometry: LAError.Code?) -> SignTrouble? {
        let away: [LAError.Code] = [.biometryNotAvailable, .notInteractive]
        let own = e.domain == LAErrorDomain ? LAError.Code(rawValue: e.code) : nil
        if (own ?? biometry).map(away.contains) == true || (e.domain == NSOSStatusErrorDomain && e.code == Int(errSecInteractionNotAllowed)) {
            return .macUnavailable
        }
        return Keys.signTrouble(e, biometry: biometry)
    }

    /// This Mac's device name for the relays. Each relay has the name of its last pairing (`Relay.device`).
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
    private var facts: [String: TrustedHosts.Fact] { load("pins-info.json", [String: TrustedHosts.Fact].self) ?? [:] }
    public var hosts: TrustedHosts { TrustedHosts(names: pins, facts: facts) }
    public var data: DeskData { load("desk-state.json", DeskData.self) ?? DeskData() }
    public var history: HistoryFile { HistoryFile(dir.appendingPathComponent("history.json")) }

    /// The desk's transport key: a Secure Enclave key on the Mac, kept as its encrypted
    /// dataRepresentation, which only this Mac's Secure Enclave can load. It signs API calls only.
    public func transport() throws -> TransportSigner {
        if ProcessInfo.processInfo.environment["AGENT_SIGN_DESK_SOFTWARE_TRANSPORT"] == "1" {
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
    /// The first file that exists and cannot be read. Agent Sign does not write over it.
    public var unreadableFile: String? {
        func check<T: Decodable>(_ name: String, _ empty: T) -> String? {
            (try? loadForWrite(name, empty: empty)) == nil ? dir.appendingPathComponent(name).path : nil
        }
        return check("relays.json", [Relay]()) ?? check("keys.json", [DeskKey]()) ?? check("pins.json", [String: String]())
    }

    public func log(_ event: HistoryEntry.Event, _ name: String = "") {
        try? history.add([HistoryEntry(date: Date(), .event(event, name))])
    }

    // MARK: Trusted hosts

    /// Names a host key. Both texts as the owner typed them. Returns the other keys with that name.
    @discardableResult
    public func trust(_ fingerprint: String, as name: String, relay: String? = nil) throws -> [String] {
        let name = try TrustedHosts.typedName(name)
        guard TrustedHosts.isFingerprint(fingerprint) else {
            throw DeskKeyRules.Refusal("That is not a whole fingerprint. It has SHA256: and 43 characters.")
        }
        let others = try updateHosts {
            $0.trust(fingerprint, as: name, relay: relay)
            return $0.others(named: name, than: fingerprint)
        }
        log(.trusted, name)
        return others
    }

    public func renameHost(_ fingerprints: [String], to name: String) throws {
        let name = try TrustedHosts.typedName(name)
        try updateHosts { $0.rename(fingerprints, to: name) }
    }

    public func removeHosts(_ fingerprints: [String]) throws {
        let names = try updateHosts { h in
            defer { h.remove(fingerprints) }
            return Set(fingerprints.compactMap { h.names[$0] })
        }
        for n in names.sorted() { log(.removedHost, n) }
    }

    // MARK: This Mac

    /// Sets the name for the next pairings. A relay keeps the name that it has.
    public func setDevice(_ text: String) throws {
        guard let name = DeviceName.typed(text) else { throw DeskKeyRules.Refusal(DeviceName.refusal) }
        try Data(name.utf8).write(to: dir.appendingPathComponent("device"), options: .atomic)
    }

    /// A Touch ID key that signed now works with the fingers that are set up now.
    func noteKeyWorks(_ key: DeskKey) {
        guard key.isEnclave, key.protection == .touchID, let now = Biometry.state, now != key.biometry else { return }
        _ = try? updateKeys { keys in
            var keys = keys
            for i in keys.indices where keys[i].name == key.name && keys[i].line == key.line { keys[i].biometry = now }
            return keys
        }
    }

    /// The Mac keys that stopped working because Touch ID was set up again. Not a key whose state is
    /// not known.
    public func deadKeys() -> Set<String> {
        let kept = keys.filter { $0.isEnclave && $0.protection == .touchID && $0.biometry != nil }
        guard !kept.isEmpty else { return [] }
        let now = Biometry.state
        return Set(kept.filter { Biometry.changed($0.biometry, now: now) }.map(\.name))
    }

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
        /// Relay name: the key that the other device holds, or why the call did not work.
        public var held: [String: String] = [:], troubles: [String: RelayTrouble] = [:]
        public var summary: String { DeskKeyRules.syncSummary(synced: synced, failed: failed) }
        public init() {}

        /// Why the relay did not take every key, for the window. nil: it did.
        public func problem(_ relay: String) -> String? {
            guard let raw = failed[relay] else { return nil }
            let known = held[relay].map(RelayTrouble.keyHeld) ?? troubles[relay]
            return known.map { CardText.trouble($0, relay: relay, .mac).fact } ?? PhoneText.sentence(CutText(ShownText.oneLine(raw)).shown)
        }

        /// For the window. nil: every relay has the keys, or there is none.
        var words: String? {
            var out: [String] = []
            let away = failed.keys.filter { held[$0] == nil }.sorted()
            if !away.isEmpty { out.append("Not sent to \(PhoneText.list(away)). Agent Sign tries again every 30 seconds.") }
            out += held.keys.sorted().compactMap(problem)
            return out.isEmpty ? nil : out.joined(separator: " ")
        }
    }

    public struct Outcome {
        /// False when the key material was not (fully) made or destroyed.
        public var ok: Bool
        public var message: String
        /// For the window, without the relays.
        public var words: Words
        /// The new public key.
        public var publicKey: String?
        public var sync: SyncReport
        /// The message and which relays took the change.
        public var text: String {
            let s = sync.synced.isEmpty && sync.failed.isEmpty ? "" : " " + sync.summary
            return message + s
        }

        public var end: KeyEnd {
            var w = words
            w.sentence = [words.sentence, sync.words].compactMap { $0 }.joined(separator: " ")
            if w.sentence?.isEmpty == true { w.sentence = nil }
            return KeyEnd(w, publicKey: publicKey)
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
    public var yubiKeyDelete: (YubiKeyManager.Target, Data, String) throws -> YubiKeyManager.Deletion = YubiKeyManager.delete
    /// Slot, serial. No PIN.
    public var yubiKeySlotState: (String, String) -> DeskKeyRules.SlotState = YubiKeyManager.slotState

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
        guard pinTries.mayTry else { throw Refusal(YubiKeyPINTries.limitText, CardText.pin(.blocked), canTryAgain: false) }
        guard let err = pinTries.attempt({ loadYubiKey(pin, agentSocket) }) else { return }
        guard YubiKeyLoader.usedPIN(err) else {
            throw Refusal("The YubiKey did not load into the ssh-agent (\(err)). Agent Sign did not change the YubiKey or the key list.",
                          CardText.pin(YubiKeyLoader.step(after: err)))
        }
        var text = "The PIN did not load the YubiKey into the ssh-agent (\(err)). Agent Sign did not try the PIN again, and did not change the YubiKey or the key list. Check the PIN: the YubiKey locks after 3 wrong PINs."
        text += " The check unloaded the YubiKey from the ssh-agent. To load it again, run yk-load, or: ssh-add -s \(YubiKeyLoader.provider)."
        if creating {
            text += " A YubiKey with no keys at all cannot load, so Agent Sign cannot check the PIN: make its first key by hand with ykman (see the Agent Sign README), then make the others here."
        }
        let mayTry = pinTries.mayTry
        throw Refusal(text, CardText.pin(mayTry ? .wrong : .blocked), canTryAgain: mayTry)
    }

    /// Stops before the PIN when no slot of the one YubiKey holds a key: then no PIN can load it. A slot
    /// that cannot be read says nothing, and stops nothing here.
    private func refuseEmptyYubiKey(_ serial: String, wanted: KeyNames.YubiKeySlot = KeyNames.yubiKeySlots[0]) throws {
        guard agentYubiKeys().isEmpty, KeyNames.yubiKeySlots.allSatisfy({ yubiKeySlotState($0.slot, serial) == .empty }) else { return }
        let make = DeskKeyRules.firstKeyCommand(wanted)
        throw Refusal("The YubiKey has no keys at all, so the ssh-agent cannot load it, and Agent Sign cannot check the PIN. Make its first key by hand: \(make)",
                      Words(.notice, "This YubiKey has no keys yet, so Agent Sign cannot check its PIN. The PIN was not used. Make the first key in Terminal, then try again:", command: make))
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
                    throw Refusal("\(store.enclaveURL(name).path) already exists, but keys.json has no \(name). Agent Sign does not write over a key file. Use another label, or move the file away.",
                                  CardText.Keys.fileExists(store.enclaveURL(name).path))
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
        store.log(.madeKey, name)
        return Outcome(ok: true, message: "Made \(name) (\(fp)) in the Mac's Secure Enclave.", words: Words(.ok, "Made \(name)"), publicKey: k.line, sync: await sync())
    }

    /// Makes a new Mac key in the place of one that stopped working when Touch ID was set up again. The
    /// old key file comes back when that fails.
    public func replaceMacKey(_ name: String) async throws -> Outcome {
        let url = store.enclaveURL(name), old = url.appendingPathExtension("old"), fm = FileManager.default
        var made: DeskStore.DeskKey?
        try store.updateKeys { keys in
            guard let i = keys.firstIndex(where: { $0.name == name && $0.isEnclave }) else { throw Refusal("\(name) is not a Mac Secure Enclave key.") }
            guard store.deadKeys().contains(name) else {
                // Also while Touch ID is locked: then nobody can tell.
                throw Refusal("Agent Sign cannot see that \(name) stopped working, so it does not replace it. Nothing was changed.")
            }
            let hadFile = fm.fileExists(atPath: url.path)
            if hadFile {
                try? fm.removeItem(at: old)
                try fm.moveItem(at: url, to: old)
            }
            var new = keys
            do {
                new[i] = try makeEnclaveKey(name)
                try store.saveKeys(new)
            } catch {
                try? store.destroyEnclaveKey(name)
                if hadFile { try? fm.moveItem(at: old, to: url) }
                throw error
            }
            try? fm.removeItem(at: old)
            made = new[i]
            return new
        }
        guard let k = made else { throw Refusal("No key was made.") }
        store.log(.madeKey, name)
        return Outcome(ok: true, message: "Made a new \(name). The old one no longer worked.", words: Words(.ok, "Made a new \(name)", "Install its public key where you used the old one."),
                       publicKey: k.line, sync: await sync())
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
        var ok = true, message = "Deleted \(name). It cannot sign again.", words = Words(.ok, "Deleted \(name)")
        do {
            try store.destroyEnclaveKey(name)
            store.log(.deletedKey, name)
        } catch {
            ok = false
            message = "Removed \(name) from Agent Sign, but could not delete \(store.enclaveURL(name).path): \(error)"
            words = Words(.danger, "\(name) was not deleted", "Agent Sign does not use it any more, but its file is still there: \(store.enclaveURL(name).path).")
        }
        return Outcome(ok: ok, message: message, words: words, sync: await sync())
    }

    // MARK: YubiKey keys

    /// Takes a YubiKey key out of Agent Sign. The key stays on the YubiKey.
    public func removeYubiKeyKey(_ name: String, confirm: String) async throws -> Outcome {
        try store.updateKeys { keys in
            guard keys.contains(where: { $0.name == name && !$0.isEnclave }) else {
                throw Refusal("\(name) is not a YubiKey key in Agent Sign.")
            }
            try checkRemoval(name, confirm: confirm, keys: keys)
            return keys.filter { $0.name != name }
        }
        return Outcome(ok: true, message: "Removed \(name) from Agent Sign. The key stays on the YubiKey.",
                       words: Words(.ok, "Removed \(name)"), sync: await sync())
    }

    /// Adds a key that the agent shows for a YubiKey slot and keys.json lacks.
    public func addFromYubiKey(_ name: String) async throws -> Outcome {
        guard KeyNames.yubiKeySlot(named: name) != nil else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard let id = agentYubiKeys()[name], let pub = try? SSHPublicKey(blob: id.blob) else {
            throw Refusal("The ssh-agent shows no key for \(name). Plug in the YubiKey and load it (yk-load).",
                          Words(.notice, "The YubiKey does not show this key now. Load the YubiKey, then try again."))
        }
        try store.updateKeys { keys in
            guard !keys.contains(where: { $0.name == name }) else { throw Refusal("Agent Sign already has \(name).") }
            guard !keys.contains(where: { $0.blob == id.blob }) else { throw Refusal("Agent Sign already has this key under another name.") }
            return keys + [.init(name: name, line: pub.line(comment: "yubikey-\(name)"), source: .agent)]
        }
        return Outcome(ok: true, message: "Added \(name) (\(pub.fingerprint)) from the YubiKey.", words: Words(.ok, "Added \(name)"), publicKey: pub.line(comment: "yubikey-\(name)"),
                       sync: await sync())
    }

    /// Loads the YubiKey into the ssh-agent, with one PIN try.
    public func load(pin: String) throws -> Outcome {
        guard DeskKeyRules.isPlausiblePIN(pin) else { throw Refusal("A YubiKey PIN has 6 to 8 characters.", CardText.pin(.notAPIN)) }
        // Without ykman nothing tells the serial, and one YubiKey can be loaded all the same.
        guard YubiKeyManager.usbDeviceCount() <= 1 else { throw Refusal("More than one YubiKey is plugged in.", Words(.notice, CardText.Keys.twoYubiKeys)) }
        if let serial = try? yubiKeySerial() { try refuseEmptyYubiKey(serial) }
        try checkPIN(pin)
        return Outcome(ok: true, message: "Loaded the YubiKey into the ssh-agent.", words: Words(.ok, "The YubiKey is loaded"), sync: SyncReport())
    }

    /// Makes a key in an empty YubiKey slot, loads it into the agent, and adds it. Only with
    /// exactly one YubiKey plugged in; every ykman call goes to that YubiKey. A wrong PIN costs
    /// one try: after a failure nothing uses the PIN again. `beforeTouch`: the PIN was right, and the
    /// YubiKey asks for a touch soon.
    public func createOnYubiKey(_ name: String, pin: String, beforeTouch: () -> Void = {}) async throws -> Outcome {
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard try !store.keysForWrite().contains(where: { $0.name == name }) else { throw Refusal("Agent Sign already has \(name).") }
        guard DeskKeyRules.isPlausiblePIN(pin) else { throw Refusal("A YubiKey PIN has 6 to 8 characters.", CardText.pin(.notAPIN)) }
        let serial = try yubiKeySerial()
        // What needs no PIN comes first, so a full slot costs no try.
        if case .occupied(let why) = yubiKeySlotState(slot.slot, serial) {
            throw Refusal("Slot \(slot.slot) is not empty (\(why)). Agent Sign creates keys only in an empty slot.", CardText.Keys.slotNotEmpty(slot.slot), canTryAgain: false)
        }
        try refuseEmptyYubiKey(serial, wanted: slot)
        // A wrong PIN must fail before any ykman write: ykman's first PIN use is the certificate
        // step, after the key exists. So the PIN is checked every time, by loading the YubiKey
        // into the agent. When that fails for any reason, nothing is written.
        try checkPIN(pin, creating: true)
        beforeTouch()
        let point = try yubiKeyCreate(slot, pin, serial)
        let blob = SSHSignature.p256PublicKeyBlob(x963: point)
        let pub = try SSHPublicKey(blob: blob)
        try store.updateKeys { keys in
            keys.filter { $0.name != name } + [.init(name: name, line: pub.line(comment: "yubikey-\(name)"), source: .agent)]
        }
        store.log(.madeKey, name)
        var message = "Made \(name) (\(pub.fingerprint)) in slot \(slot.slot) of YubiKey \(serial)."
        var words = Words(.ok, "Made \(name)")
        // The check and ykman took the PIN, so this reload uses a PIN known to work.
        if let err = loadYubiKey(pin, agentSocket) {
            words.sentence = "The first request asks for the PIN."
            message += " The ssh-agent did not load it (\(err)): the first request asks for the PIN."
        } else if let id = agentYubiKeys()[name], id.blob != blob {
            message += " Warning: the ssh-agent shows another key for slot \(slot.slot)."
            words = Words(.notice, "Made \(name)", "But the ssh-agent shows another key for slot \(slot.slot).")
        }
        return Outcome(ok: true, message: message, words: words, publicKey: pub.line(comment: "yubikey-\(name)"), sync: await sync())
    }

    /// The YubiKey and slot that a delete of `name` would act on: the one YubiKey plugged in,
    /// and only when its slot holds the key keys.json has for `name`. No PIN. The window and the
    /// CLI show its serial and fingerprint before they ask for the PIN.
    public func yubiKeyDeleteTarget(_ name: String) throws -> YubiKeyManager.Target {
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard let key = try store.keysForWrite().first(where: { $0.name == name }) else {
            throw Refusal("Agent Sign has no key named \(name). It deletes only a YubiKey key that it holds.")
        }
        guard !key.isEnclave else { throw Refusal("\(name) is not a YubiKey key.") }
        return try yubiKeyTarget(slot, key.blob, nil)
    }

    /// Deletes a key from the YubiKey and from Agent Sign. Only with the setting "Allow deleting
    /// keys from the YubiKey" on (`allowed`); the caller turns the setting off after a delete.
    ///
    /// Before any PIN use or change: exactly one YubiKey (by serial, and `serial` when the owner
    /// confirmed one), and its slot holds the same key as keys.json. Then the PIN is checked once.
    /// A wrong PIN stops there. The agent is loaded again only after a delete.
    public func deleteFromYubiKey(_ name: String, confirm: String, pin: String, allowed: Bool, serial: String? = nil) async throws -> Outcome {
        guard allowed else { throw Refusal("Turn on \"Allow deleting keys from the YubiKey\" first.") }
        guard let slot = KeyNames.yubiKeySlot(named: name) else { throw Refusal("\(name) is not a YubiKey slot name.") }
        guard DeskKeyRules.isPlausiblePIN(pin) else { throw Refusal("A YubiKey PIN has 6 to 8 characters.", CardText.pin(.notAPIN)) }
        if let r = DeskKeyRules.confirmationRefusal(typed: confirm, name: name) { throw r }
        let keys = try store.keysForWrite()
        guard let key = keys.first(where: { $0.name == name }) else {
            throw Refusal("Agent Sign has no key named \(name). It deletes only a YubiKey key that it holds.")
        }
        guard !key.isEnclave else { throw Refusal("\(name) is not a YubiKey key.") }
        try checkRemoval(name, confirm: confirm, keys: keys)
        let target = try yubiKeyTarget(slot, key.blob, serial)
        try checkPIN(pin)
        // Out of Agent Sign first, so a failed YubiKey step leaves no key that the relays still send.
        try store.updateKeys { now in
            guard now.contains(where: { $0.name == name && $0.blob == key.blob }) else {
                throw Refusal("keys.json changed meanwhile. Nothing deleted from the YubiKey. Try again.")
            }
            try checkRemoval(name, confirm: confirm, keys: now)
            return now.filter { $0.name != name }
        }
        var ok = true
        var message: String, words = Words(.ok, "Deleted \(name)")
        do {
            let gone = try yubiKeyDelete(target, key.blob, pin)
            store.log(.deletedKey, name)
            if let why = gone.keyStays { words = Words(.notice, "\(name) is not deleted completely", why) }
            message = gone.note + " (YubiKey \(target.serial), \(target.fingerprint))"
            // Load the YubiKey again, so the agent drops the deleted key. With no key left,
            // ssh-add can fail: that is fine.
            _ = loadYubiKey(pin, agentSocket)
        } catch {
            ok = false
            message = "Removed \(name) from Agent Sign, but the YubiKey delete failed: \(error)"
            words = KeyEnd("\(name) was not deleted", failed: error).words
            words.sentence = "Agent Sign does not use it any more, but it is still on the YubiKey. " + (words.sentence ?? "")
        }
        return Outcome(ok: ok, message: message, words: words, sync: await sync())
    }

    // MARK: Relays

    /// Sends every key to every paired relay (or only the stale ones, or only `rk`), and records
    /// which did not take it in relays.json (`keysStale`).
    public func sync(onlyStale: Bool = false, rk: String? = nil) async -> SyncReport {
        var report = SyncReport()
        let relays = store.relays.filter { (!onlyStale || $0.keysStale == true) && (rk == nil || $0.rk == rk) }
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
            for r in relays { report.failed[r.name] = "keys.json holds no keys, so Agent Sign does not send it" }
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
                    let (held, sent) = try await send(lines, to: client)
                    let name = held?.name
                    try? store.updateData {
                        $0.relays[r.rk, default: RelayRecord()].sentKeys = sent
                        $0.relays[r.rk]?.heldKey = name
                    }
                    if let held {
                        report.failed[r.name] = held.why + "; the other keys were sent"
                        report.held[r.name] = held.name
                        report.partly.insert(r.name)
                        results[r.rk] = false
                    } else {
                        report.synced.append(r.name)
                        results[r.rk] = true
                    }
                } catch {
                    report.failed[r.name] = "\(error)"
                    report.troubles[r.name] = (error as? RelayError).map { RelayTrouble($0, relay: r.name) }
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
    /// deleted must still leave the relay. Returns the first key left out with what the relay said
    /// about all of them, and the set that it took.
    private func send(_ lines: [String: String], to client: RelayClient) async throws -> (held: (name: String, why: String)?, sent: [String: String]) {
        var left = lines
        var held: [(name: String, why: String)] = []
        while true {
            do {
                try await client.updateKeys(left)
                return (held.first.map { ($0.name, held.map(\.why).joined(separator: ", ")) }, left)
            } catch let e as RelayError where e.status == 409 && !e.unsigned {
                guard left.count > 1, let name = DeskKeyRules.heldKeyName(in: e.description), left[name] != nil else { throw e }
                left[name] = nil
                held.append((name, e.description))
            }
        }
    }

    /// What is left to do after a relay was removed here.
    public struct Removal: Equatable, Sendable {
        public var relay: Relay
        /// Why the relay did not remove this Mac. nil: it did.
        public var problem: String?
        /// The same, when the relay answered or could not be reached.
        public var trouble: RelayTrouble?
        /// The relay still has this Mac on its list, as far as this Mac knows.
        public var staysThere: Bool
        /// The command for the relay's machine. nil: this Mac does not know its name there.
        public var command: String? { relay.device.map(DeviceName.unpairCommand) }

        public init(relay: Relay, problem: String? = nil, trouble: RelayTrouble? = nil, staysThere: Bool) {
            self.relay = relay
            self.problem = problem
            self.trouble = trouble
            self.staysThere = staysThere
        }
    }

    /// How long a relay may take to remove this Mac, before it is only removed here.
    public static var removeTimeout: TimeInterval = 8

    /// Removes a paired relay on this Mac, after it asked the relay to remove this device. The
    /// relay's answer does not matter for the first part.
    public func remove(_ relay: Relay) async throws -> Removal {
        var out = Removal(relay: relay, staysThere: false)
        do {
            let client = RelayClient(relay: relay, signer: try transport(), session: session, useLocal: true)
            try await withTimeout(Self.removeTimeout) { try await client.removeDevice() }
        } catch {
            out.problem = "\(error)"
            out.trouble = (error as? RelayError).map { RelayTrouble($0, relay: relay.name) }
            // A relay that does not know this Mac has nothing to remove.
            out.staysThere = out.trouble != .unpaired && out.trouble != .removedNotSaved
        }
        try store.updateRelays { $0.filter { $0.rk != relay.rk } }
        try? store.updateData { $0.relays[relay.rk] = nil }
        store.log(.removedRelay, relay.name)
        return out
    }

    /// `remove`, with the text for the command line.
    public func forget(_ relay: Relay) async throws -> String {
        let r = try await remove(relay)
        guard let why = r.problem else { return "forgot \(relay.name). The relay removed this device." }
        let failed = "forgot \(relay.name), but the relay did not remove this device (\(why)). On the relay's machine, run: "
        if let command = r.command { return failed + command }
        return failed + "sudo agent-sign devices. Find this Mac in the list (its name can be \(store.device)), then run: sudo agent-sign unpair <its name in the list>"
    }

    private func withTimeout(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                var e = RelayError("no answer in \(Int(seconds)) seconds")
                e.unreachable = true
                throw e
            }
            defer { group.cancelAll() }
            try await group.next()
        }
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

/// How a request ended without this card: in the words of the relay, and as the card shows it.
struct RequestEnd: Equatable {
    var why: String
    var phase: RequestPhase
}

/// Set from any thread: what the relay said about a request while its card was up.
final class EndedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var end: RequestEnd?
    private var other = false
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var value: RequestEnd? { locked { end } }
    /// The relay sent other content under the same ID.
    var changed: Bool { locked { other } }
    func set(_ e: RequestEnd) { locked { end = e } }
    func setChanged() { locked { other = true } }
}

/// One try to sign. Only its first end counts: a signature that comes after Cancel, or after the end
/// of the request, goes nowhere. A YubiKey cannot take its blink back, so that can happen.
final class SigningTry: @unchecked Sendable {
    enum Outcome { case signed(Data), failed(Error), canceled }

    private let lock = NSLock()
    private var context: LAContext?
    private var outcome: Outcome?
    private var waiter: CheckedContinuation<Outcome, Never>?

    /// Before the Touch ID prompt. False: it is over, so no prompt may show.
    func begin(_ c: LAContext) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard outcome == nil else { return false }
        context = c
        return true
    }

    func finish(_ o: Outcome) {
        lock.lock()
        guard outcome == nil else { return lock.unlock() }
        outcome = o
        let w = waiter, c = context
        (waiter, context) = (nil, nil)
        lock.unlock()
        // Takes the prompt away.
        if case .canceled = o { c?.invalidate() }
        w?.resume(returning: o)
    }

    func value() async -> Outcome {
        await withCheckedContinuation { c in
            lock.lock()
            if let o = outcome {
                lock.unlock()
                return c.resume(returning: o)
            }
            waiter = c
            lock.unlock()
        }
    }
}

/// The tries of one card. `stop`: the request is over, so the open try ends and no other one starts.
final class SigningTries: @unchecked Sendable {
    private let lock = NSLock()
    private var now: SigningTry?
    private var stopped = false

    func start() -> SigningTry {
        let t = SigningTry()
        lock.lock()
        now = t
        let over = stopped
        lock.unlock()
        if over { t.finish(.canceled) }
        return t
    }

    func stop() {
        lock.lock()
        stopped = true
        let t = now
        lock.unlock()
        t?.finish(.canceled)
    }
}

/// A wait that a button can end.
final class Poke: @unchecked Sendable {
    private let lock = NSLock()
    private var poked = false
    func poke() { lock.lock(); poked = true; lock.unlock() }
    private func take() -> Bool { lock.lock(); defer { poked = false; lock.unlock() }; return poked }

    func wait(_ seconds: TimeInterval) async {
        let end = Date().addingTimeInterval(seconds)
        while !take(), Date() < end { try? await Task.sleep(nanoseconds: UInt64(min(0.1, max(0.001, end.timeIntervalSinceNow)) * 1_000_000_000)) }
    }
}

/// Gives the screen to one card at a time. The card that expires first goes first, and a refused
/// request waits for every other one.
actor CardTurn {
    private struct Waiter {
        let id: Int
        let expires: Date
        let isRefused: Bool
        let resume: CheckedContinuation<Void, Never>
    }

    private var busy = false
    private var next = 0
    private var waiters: [Waiter] = []

    /// Waits for the turn. The caller must call `release`. Returns true when it had to wait.
    @discardableResult
    func acquire(expires: Date, isRefused: Bool = false) async -> Bool {
        if !busy {
            busy = true
            return false
        }
        next += 1
        let id = next
        await withCheckedContinuation { waiters.append(Waiter(id: id, expires: expires, isRefused: isRefused, resume: $0)) }
        return true
    }

    func release() {
        // The turn passes straight to the next waiter: `busy` stays true.
        guard let i = waiters.indices.min(by: { a, b in
            let (x, y) = (waiters[a], waiters[b])
            if x.isRefused != y.isRefused { return y.isRefused }
            return (x.expires, x.id) < (y.expires, y.id)
        }) else {
            busy = false
            return
        }
        waiters.remove(at: i).resume.resume()
    }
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
/// Each request has its own task too. Only the cards wait for each other (`CardTurn`). So an open card
/// holds up no poll, presence report, or answer. Every value that these tasks share is in `state`, behind `lock`. Set the public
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
        /// The request as the relay listed it, once it could not be fetched. Nothing else is known
        /// of it when it ends.
        var listed: SignRequest?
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
        /// Per relay: no card for a refused request before this time.
        var nextRefusedCard: [String: Date] = [:]
        /// Requests that wait for an answer here, and the one that has the card.
        var waiting: [DeskWaiting] = []
        var open: String?
        /// Both only in memory.
        var denials = RecentDenials()
        var count = RequestCount()
        var working = 0
        /// By relay rk: what the desk knows, and what it wrote last.
        var records: [String: RelayRecord] = [:]
        var savedRecords: [String: RelayRecord] = [:]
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

    /// How often a card without a YubiKey, or with a PIN field, looks at the YubiKey again.
    var keyCheckEvery: TimeInterval = 0.5
    /// A YubiKey that wants a touch waits for it this long at least. One that refuses sooner did not
    /// ask for a touch, and can have forgotten its PIN.
    var shortestTouchWait: TimeInterval = 5
    /// How often the desk asks how a request ended after its time, and for how long.
    var askEvery: TimeInterval = 1
    var askAtMost: TimeInterval = 35

    /// The requests that wait for an answer, the one on the card first. Called when they change.
    public var onWaiting: ([DeskWaiting]) -> Void = { _ in }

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

    /// When the relay answered last. The file has only a time of each minute.
    public func lastAnswer(_ rk: String) -> Date? { locked { $0.records[rk]?.lastAnswer } }

    /// The owner asks: also the relays that the desk leaves alone for a while.
    public func tryAgain() {
        locked { $0.skipUntil = [:] }
        startPolls()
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
            s.records = s.records.filter { rks.contains($0.key) }
            s.savedRecords = s.savedRecords.filter { rks.contains($0.key) }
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
            remember(relay) { $0.failed(error, at: Date()) }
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
        remember(relay) { $0.answered(at: Date()) }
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

    /// Keeps the last answer and the last error of a relay. The disk gets only what is news.
    private func remember(_ relay: Relay, _ change: (inout RelayRecord) -> Void) {
        let new: RelayRecord = locked { s in
            var r = s.records[relay.rk] ?? store.data.relays[relay.rk] ?? RelayRecord()
            change(&r)
            s.records[relay.rk] = r
            return r
        }
        let old = locked { $0.savedRecords[relay.rk] }
        if let old, !new.isNews(after: old) { return }
        // Not a relay that the owner removed while the poll ran.
        guard store.relays.contains(where: { $0.rk == relay.rk }) else { return }
        let saved: Void? = try? store.updateData {
            $0.relays[relay.rk, default: RelayRecord()].lastAnswer = new.lastAnswer
            $0.relays[relay.rk]?.fault = new.fault
        }
        if saved != nil { locked { $0.savedRecords[relay.rk] = new } }
    }

    /// Marks the poll as good, and returns the requests to work on now: the new ones, and those
    /// whose fetch failed before.
    private func take(_ pending: [SignRequest], relay: Relay) -> [(SignRequest, Seen)] {
        var lost: [Seen] = []
        defer {
            for v in lost {
                guard let r = v.listed else { continue }
                save(entry(r, Checks.review(r, relay: relay, context: context), seen: v, relay: relay, .notFetched))
            }
        }
        return locked { s in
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
                let keep = v.rk != relay.rk || v.phase == .active || listed.contains(k) || now < v.deadline.addingTimeInterval(60)
                if !keep, v.phase == .waiting { lost.append(v) }
                return keep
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
        /// The entry for the history. nil: this Mac never knew what the request was.
        case done(DeskEvent, HistoryEntry? = nil)
    }

    private func entry(_ r: SignRequest, _ v: Review, seen: Seen, relay: Relay, _ result: HistoryEntry.Result, granted: Int? = nil,
                       reason: String? = nil, signedID: String? = nil) -> HistoryEntry {
        HistoryEntry(date: Date(), v, request: r, relay: relay, result: result, asked: seen.first, granted: granted,
                     reason: reason.map { ShownText.oneLine($0) }, signedID: signedID, words: .mac)
    }

    private func save(_ e: HistoryEntry) {
        do { try store.history.add([e]) } catch { log("the history was not saved (\(error))") }
    }

    /// How the relay says that a request ended: "approved on iphone", "expired", "key removed".
    /// `sent`: what this Mac answered. A signature that left this Mac is never "expired".
    private static func result(ended why: String, sent: RequestPhase.Answer? = nil) -> HistoryEntry.Result {
        let known = ["approved", "denied", "expired"].contains(why)
        var now = SignRequest(id: "", relay: "", rk: "", state: known ? why : "failed", created: 0, expires: 0, key: "", publicKey: "", data: "")
        now.result = why
        return RequestPhase(endOf: now, sent: sent).flatMap(HistoryEntry.result) ?? .ended
    }

    private func finish(_ r: SignRequest, relay: Relay, _ end: End) {
        if case .done(_, let e?) = end { save(e) }
        locked { s in
            let k = relay.rk + r.id
            switch end {
            case .done(let e, _):
                s.seen[k]?.phase = .done
                s.events.append(e)
            case .retry(let line):
                s.seen[k]?.phase = .waiting
                s.seen[k]?.listed = r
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
        let hosts = store.hosts
        return CheckContext(keyBlobs: blobs, hostPins: hosts.names, pinInfo: hosts.info)
    }

    /// The checks, plus what this Mac's known_hosts says about a login host.
    private func review(_ r: SignRequest, seen: Seen, relay: Relay) -> Review {
        var c = context
        // The relay's clock, from the time it made the request (see `take`).
        c.now = Date(timeIntervalSince1970: TimeInterval(r.created) + Date().timeIntervalSince(seen.first))
        var review = Checks.review(r, relay: relay, context: c)
        // The key as the host sent it, and the plain key of a host certificate. A blob that Agent Sign
        // cannot read still has the first one.
        let prints = Set((r.binds ?? []).compactMap { Data(base64Encoded: $0.hostKey) }.flatMap {
            [KnownHosts.fingerprint($0), (try? SSHPublicKey.hostKey(blob: $0))?.key.fingerprint].compactMap { $0 }
        })
        // ssh never takes such a key, so nothing here may approve it, trusted before or not.
        if let file = prints.lazy.compactMap(KnownHosts.revokedIn).first {
            review.suggestedHostName = nil
            if case .approvable = review.status { review.refuse(.revoked(file: file)) }
            return review
        }
        guard let fp = review.unknownHostKey else { return review }
        if let file = KnownHosts.unread(), case .login(var f)? = review.facts {
            f.unreadKnownHosts = file
            review.facts = .login(f)
        }
        // An unknown login host: name it from this Mac's known_hosts.
        let known = KnownHosts.names(for: fp)
        if !known.isEmpty {
            // The name typed in the ssh command comes first; known_hosts may hold only addresses.
            // Never suggest a name that another pinned host key already has.
            review.suggestedHostName = review.suggestedHostName ?? known.first { !context.hostNameInUse($0) }
            if case .login(var f)? = review.facts {
                f.knownAs = known.map(ShownText.oneLine)
                review.facts = .login(f)
            }
            review.rows.insert(.init("checkmark.circle", "ssh knows", known.prefix(4).joined(separator: ", ")),
                               at: min(2, review.rows.count))
        }
        return review
    }

    /// One request while the desk works on it.
    private struct Job {
        let r: SignRequest
        let seen: Seen
        let relay: Relay
        let client: RelayClient
        /// nil only for a refused request: nothing can sign it.
        let key: DeskStore.DeskKey?
        let data: Data
        let number: Int
        let deniedMinutesAgo: Int?
        var id: String { relay.rk + r.id }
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
        var review = review(fresh, seen: seen, relay: relay)
        let tag = "\(relay.name) \(review.kindLabel.lowercased()) \"\(review.title)\""
        func note(_ result: HistoryEntry.Result, granted: Int? = nil, reason: String? = nil, signedID: String? = nil) -> HistoryEntry {
            entry(fresh, review, seen: seen, relay: relay, result, granted: granted, reason: reason, signedID: signedID)
        }
        if case .finished = review.status {
            return .done(DeskEvent("\(tag): not pending", .ended), note(Self.result(ended: fresh.result ?? fresh.state)))
        }
        let key = store.keys.first { $0.name == fresh.key }, data = Data(base64Encoded: fresh.data)
        let (number, denied) = locked { s in
            (s.count.number(rk: relay.rk, id: fresh.id, now: Date()), s.denials.minutesAgo(review, now: Date()))
        }
        let job = Job(r: fresh, seen: seen, relay: relay, client: client, key: key, data: data ?? Data(), number: number, deniedMinutesAgo: denied)
        if let why = review.refusal {
            // A relay must not fill the screen with bad requests.
            guard mayShowRefused(relay) else {
                return await deny(job, review, line: "\(tag): refused (\(why.technical))", .refused, note(.refused))
            }
        } else {
            guard let key, data != nil else {
                return .done(DeskEvent("\(tag): failed (no such key)", .failed), note(.failed, reason: "no such key"))
            }
            // Other devices got it too, and this Mac cannot sign: it is theirs.
            if !key.isEnclave, let others = fresh.others, !others.isEmpty, let (why, _) = await blocking({ self.missing(key) }) {
                let names = others.map(CardText.device).joined(separator: ", ")
                return .done(DeskEvent("\(tag): \(why), left to \(names)", .keyMissing), note(.leftTo(names)))
            }
        }

        addWaiting(DeskWaiting(fresh, review, relay: relay, expires: seen.deadline))
        defer { removeWaiting(job.id) }
        var trouble: SignTrouble?
        while true {
            let waited = await turn.acquire(expires: seen.deadline, isRefused: review.refusal != nil)
            setOpen(job.id)
            let end = await showCard(job, trouble: trouble, waited: waited)
            setOpen(nil)
            await turn.release()
            // The owner can have trusted the host on the card, or the host key was revoked since then.
            let after = self.review(fresh, seen: seen, relay: relay)
            if review.refusal == nil, after.unknownHostKey != review.unknownHostKey || after.refusal != nil { review = after }
            removeWaiting(job.id)

            switch end {
            case .signed(let sig, let more, let seconds):
                let until = seconds == nil ? nil : SSHCertificate.end(of: sig)
                let id = GitObjectID.of(fresh, signature: sig)
                func show(_ p: RequestPhase) { self.show(job, review, p, picked: seconds, until: until, signedID: id) }
                show(.sending(.approve))
                switch await deliver(job, approve: true, signature: sig, unsent: { poke in
                    self.show(job, review, .notConfirmed(timeOver: false), picked: seconds) { if $0 == .checkAgain { poke.poke() } }
                }) {
                case .done(let now) where now.state == "approved":
                    if let fp = review.newlyNamedHost { try? store.updateHosts { $0.noteNamed(fp) } }
                    if let until {
                        let a = OpenAccess(id: fresh.id, relay: relay.name, rk: relay.rk, key: fresh.key, until: until)
                        try? store.updateData { $0.access = OpenAccess.adding(a, to: $0.access, now: Date()) }
                    }
                    show(.approved)
                    return .done(DeskEvent("\(tag): \(now.state)\(more)", .approved), note(.approved, granted: seconds, signedID: id))
                case .done(let now):
                    let why = now.result ?? now.state
                    show(RequestPhase(endOf: now, sent: .approve) ?? .notConfirmed(timeOver: true))
                    return .done(DeskEvent("\(tag): \(now.state)\(more)", .ended), note(Self.result(ended: why, sent: .approve)))
                case .ended(let e):
                    show(e.phase)
                    return .done(ended(tag, e.why), note(HistoryEntry.result(e.phase) ?? .ended))
                case .refused(let why, let t):
                    // The relay did not take it, so the request is still open. The card says why.
                    log("\(tag): not taken (\(why))")
                    guard seen.deadline.timeIntervalSinceNow > Self.minCardTime else {
                        show(.signFailed(t))
                        return .done(DeskEvent("\(tag): failed (\(why))", .failed), note(.failed, reason: why))
                    }
                    trouble = t
                    addWaiting(DeskWaiting(fresh, review, relay: relay, expires: seen.deadline))
                    continue
                case .lost(let why):
                    // The relay can have the signature, and only its reply was lost.
                    show(.notConfirmed(timeOver: true))
                    return .done(DeskEvent("\(tag): failed (\(why))", .failed), note(.notConfirmed, reason: why))
                }
            case .denied(let v):
                if let why = v.refusal {
                    return await deny(job, v, line: "\(tag): refused (\(why.technical))", .refused, entry(fresh, v, seen: seen, relay: relay, .refused))
                }
                return await deny(job, v, line: "\(tag): denied", .denied, note(.denied))
            case .neverShown(let v):
                show(job, v, .timeUp(gaveUp: true))
                return .done(DeskEvent("\(tag): no answer at the desk", .ended), entry(fresh, v, seen: seen, relay: relay, v.refusal == nil ? .noAnswer : .refused))
            case .timedOut(let v, let result, let why):
                let (e, spoke) = await howItEnded(job, v)
                let last = HistoryEntry.result(e.phase)
                switch last {
                // The relay ended it because nobody answered. This Mac knows more.
                case .expired?, nil:
                    return .done(DeskEvent("\(tag): no answer at the desk", .ended), entry(fresh, v, seen: seen, relay: relay, result, reason: why))
                case .notKnown? where spoke:
                    return .done(DeskEvent("\(tag): no answer at the desk", .ended), entry(fresh, v, seen: seen, relay: relay, result, reason: why))
                case .notKnown?: return .done(DeskEvent("\(tag): no answer at the desk, and the relay did not say how it ended", .ended), note(.notKnown))
                case let last?: return .done(ended(tag, e.why), note(last))
                }
            case .ended(let e):
                show(job, review, e.phase)
                return .done(ended(tag, e.why), note(HistoryEntry.result(e.phase) ?? .ended))
            }
        }
    }

    private func ended(_ tag: String, _ why: String) -> DeskEvent {
        DeskEvent("\(tag): \(why)", why.hasPrefix("approved") ? .approvedElsewhere : .ended)
    }

    /// At most one card a minute for the refused requests of a relay.
    private func mayShowRefused(_ relay: Relay) -> Bool {
        locked { s in
            guard Date() >= s.nextRefusedCard[relay.rk] ?? .distantPast else { return false }
            s.nextRefusedCard[relay.rk] = Date().addingTimeInterval(60)
            return true
        }
    }

    // MARK: The requests that wait

    private func addWaiting(_ w: DeskWaiting) { changeWaiting { $0.waiting = $0.waiting.filter { $0.id != w.id } + [w] } }
    private func removeWaiting(_ id: String) { changeWaiting { $0.waiting.removeAll { $0.id == id } } }
    private func setOpen(_ id: String?) { changeWaiting { $0.open = id } }

    private func changeWaiting(_ change: (inout State) -> Void) {
        let (before, now): ([DeskWaiting], [DeskWaiting]) = locked { s in
            func list() -> [DeskWaiting] {
                s.waiting.sorted { a, b in
                    if (a.id == s.open) != (b.id == s.open) { return a.id == s.open }
                    return (a.expires, a.id) < (b.expires, b.id)
                }
            }
            let before = list()
            change(&s)
            return (before, list())
        }
        guard now != before else { return }
        onWaiting(now)
        approver.othersWait(max(0, now.count - 1))
    }

    // MARK: The answer

    /// `entry`: for a denial that the relay took.
    private func deny(_ job: Job, _ review: Review, line: String, _ outcome: DeskEvent.Outcome, _ entry: HistoryEntry) async -> End {
        /// A check of this Mac stands, however the relay ended the request. A Deny does not.
        func instead(_ result: @autoclosure () -> HistoryEntry.Result) -> HistoryEntry {
            var e = entry
            if case .request(var r) = e.content, r.result == .denied {
                r.result = result()
                e.content = .request(r)
            }
            return e
        }
        show(job, review, .sending(.deny))
        switch await deliver(job, approve: false, unsent: { poke in
            self.show(job, review, .denyNotSent) { if $0 == .denyAgain { poke.poke() } }
        }) {
        case .done:
            locked { $0.denials.add(review, at: Date()) }
            show(job, review, .denied)
            return .done(DeskEvent(line, outcome), entry)
        case .ended(let e):
            show(job, review, e.phase)
            return .done(DeskEvent("\(line), but it had ended (\(e.why))", .ended), instead(HistoryEntry.result(e.phase) ?? .ended))
        case .refused(let why, _), .lost(let why):
            show(job, review, .timeUp(gaveUp: true))
            return .done(DeskEvent("\(line), but the relay did not take the denial (\(why))", .failed), instead(.notKnown))
        }
    }

    private enum Delivery {
        case done(SignRequest)
        /// The request was over before this answer.
        case ended(RequestEnd)
        /// The relay said no to the signature, and the request is still open.
        case refused(String, SignTrouble)
        /// Nobody knows if the relay has it.
        case lost(String)
    }

    /// Posts an answer, and sends the same answer again until the relay takes it or the request's
    /// time is over. So one lost packet does not cost the owner a second approval. `unsent` runs once,
    /// after the first try that got no reply.
    private func deliver(_ job: Job, approve: Bool, signature: Data? = nil, unsent: (Poke) -> Void) async -> Delivery {
        var wait = resendFirst, said = false
        let poke = Poke(), sent: RequestPhase.Answer = approve ? .approve : .deny
        while true {
            let error: Error
            do {
                return .done(try await job.client.answer(job.r.id, approve: approve, signature: signature))
            } catch let e as RelayError {
                if e.status == 409, !e.unsigned, let now = e.current {
                    // An earlier try got through, and its reply was lost. A request that another
                    // device approved is "failed" here, so "approved" can only be this answer.
                    if now.state == (approve ? "approved" : "denied") { return .done(now) }
                    return .ended(RequestEnd(why: now.result ?? now.state, phase: RequestPhase(endOf: now, sent: sent) ?? .ended(.other(nil))))
                }
                if RelayTrouble(e, relay: job.relay.name) == .requestGone { return .ended(RequestEnd(why: "ended", phase: .ended(.gone))) }
                // Any other signed answer to a signature is the relay's last word, but for a fault on its side.
                let again = e.unreachable || e.unsigned || e.status == 429 || (e.status ?? 0) >= 500
                guard again || !approve else { return .refused("\(e)", SignTrouble(e) ?? .other("\(e)")) }
                error = e
            } catch {
                return .lost("\(error)")
            }
            guard Date().addingTimeInterval(wait) < job.seen.deadline else { return .lost("\(error)") }
            if !said { unsent(poke) }
            said = true
            await poke.wait(wait)
            wait = min(wait * 2, 4)
        }
    }

    /// The time is over here, and only the relay knows how the request ended. `spoke`: it answered.
    private func howItEnded(_ job: Job, _ review: Review) async -> (RequestEnd, spoke: Bool) {
        show(job, review, .timeUp(gaveUp: false))
        let start = Date()
        var spoke = false
        while case let time = Date().timeIntervalSince(start), time < askAtMost {
            switch await look(job, within: min(5, askAtMost)) {
            case .ended(let e)?:
                show(job, review, e.phase)
                return (e, true)
            case .open?, .changed?: spoke = true
            case nil: break
            }
            // Each second at first, then more slowly.
            try? await Task.sleep(nanoseconds: UInt64((time < 5 * askEvery ? askEvery : 3 * askEvery) * 1_000_000_000))
        }
        let e = RequestEnd(why: "not known", phase: .timeUp(gaveUp: true))
        show(job, review, e.phase)
        return (e, spoke)
    }

    // MARK: The card

    private enum CardEnd {
        /// The signature, and a note for the log. For SSH access: the time that it gives.
        case signed(Data, String, seconds: Int?)
        /// With the review that was on the card.
        case denied(Review)
        /// Nobody answered. For the history: the result, and why.
        case timedOut(Review, HistoryEntry.Result, String?)
        /// The time was over before its turn came.
        case neverShown(Review)
        case ended(RequestEnd)
    }

    private func signsWith(_ key: DeskStore.DeskKey?) -> RequestPhase.Waiting {
        guard let key, key.isEnclave else { return .yubiKey }
        return key.protection == .password ? .password : .biometry
    }

    private func card(_ job: Job, _ review: Review, _ phase: RequestPhase) -> DeskCard {
        var c = DeskCard(request: job.r, review: review, relay: job.relay.name, phase: phase, deadline: job.seen.deadline)
        c.signsWith = signsWith(job.key)
        c.deniedMinutesAgo = job.deniedMinutesAgo
        c.requestNumber = job.number
        return c
    }

    private func show(_ job: Job, _ review: Review, _ phase: RequestPhase, picked: Int? = nil, until: Date? = nil, signedID: String? = nil,
                      press: @escaping (CardModel.Button.Action) -> Void = { _ in }) {
        var c = card(job, review, phase)
        c.picked = picked
        c.accessUntil = until
        c.signedID = signedID
        approver.show(c, press: press)
    }

    /// Shows the card and signs. The caller holds the card turn. While the card or a prompt is up, a
    /// watcher ends it when the request ends elsewhere, and a timer ends it at the deadline.
    private func showCard(_ job: Job, trouble: SignTrouble?, waited: Bool) async -> CardEnd {
        // Another card was up before this one: the request may be over. Every other card waits
        // now, so a relay that does not answer costs no time after the deadline, and 1 s before it.
        guard job.seen.deadline.timeIntervalSinceNow > Self.minCardTime else {
            return .neverShown(review(job.r, seen: job.seen, relay: job.relay))
        }
        if waited, case .ended(let e)? = await look(job, within: Self.checkTime) { return .ended(e) }
        let ended = EndedFlag(), tries = SigningTries()
        let watcher = Task { [approver, watchInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: watchInterval)
                if Task.isCancelled { return }
                if ended.value == nil {
                    switch await self.look(job) {
                    case .ended(let e)?: ended.set(e)
                    case .changed? where !ended.changed:
                        ended.setChanged()
                        guard !Task.isCancelled else { return }
                        tries.stop()
                        approver.dismiss()
                    default: break
                    }
                }
                guard ended.value != nil, !Task.isCancelled else { continue }
                tries.stop()
                approver.dismiss()
            }
        }
        // Not part of the watcher: a relay that does not answer can hold a call for a long time.
        // The clocks of the card's own timeout and of one long sleep stop while the Mac sleeps. So
        // this looks at the time of day again and again, and ends a card that is still up.
        let timer = Task { [approver, watchInterval] in
            while !Task.isCancelled {
                let left = max(0, job.seen.deadline.timeIntervalSinceNow)
                try? await Task.sleep(nanoseconds: left > 0 ? min(watchInterval, UInt64(left * 1_000_000_000)) : watchInterval)
                guard !Task.isCancelled, Date() >= job.seen.deadline else { continue }
                tries.stop()
                approver.dismiss()
            }
        }
        let end = await askAndSign(job, trouble: trouble, ended: ended, tries: tries)
        watcher.cancel()
        timer.cancel()
        // A late dismiss() must not reach the next card.
        await watcher.value
        await timer.value
        return ended.value.map { .ended($0) } ?? end
    }

    private enum Look { case open, changed, ended(RequestEnd) }

    /// What the relay says about the request now, or nil when it does not say.
    private func look(_ job: Job) async -> Look? {
        do {
            let now = try await job.client.fetch(job.r.id).request()
            guard now.id == job.r.id else { return nil }
            if let p = RequestPhase(endOf: now) { return .ended(RequestEnd(why: now.result ?? now.state, phase: p)) }
            return now.sameContent(as: job.r) ? .open : .changed
        } catch {
            guard let e = error as? RelayError, e.status == 404, !e.unsigned else { return nil }
            return .ended(RequestEnd(why: "ended", phase: .ended(.gone)))
        }
    }

    /// The same, but nil when the relay did not answer in time.
    private func look(_ job: Job, within seconds: TimeInterval) async -> Look? {
        await withTaskGroup(of: Look?.self) { group in
            group.addTask { await self.look(job) }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }

    /// Why this YubiKey key cannot sign now, or nil.
    private func missing(_ key: DeskStore.DeskKey) -> (line: String, phase: RequestPhase)? {
        // An agent that does not answer now can answer later: show the card.
        guard let inAgent = agentKeys(), !inAgent.contains(key.blob) else { return nil }
        if !yubiKeyPlugged() { return ("YubiKey missing", .noYubiKey(key: key.name)) }
        return pinTries.exhausted ? ("YubiKey not loaded", .pin(.blocked)) : nil
    }

    /// What the card must ask for before `key` can sign. `last`: the step of the last PIN, and when.
    private func phase(_ key: DeskStore.DeskKey, after last: (step: PINStep, at: Date)?) -> RequestPhase {
        guard !key.isEnclave else { return .notReady }
        let inAgent = agentKeys()
        // A YubiKey that forgot its PIN is still in the agent.
        if last?.step != .reload {
            if inAgent?.contains(key.blob) == true { return .notReady }
            if inAgent == nil, last == nil { return .notReady }
        }
        if !yubiKeyPlugged() { return .noYubiKey(key: key.name) }
        if pinTries.exhausted { return .pin(.blocked) }
        // Another PIN is on its way to the YubiKey (from the window). It can be the right one.
        if !pinTries.mayTry { return .pin(.stillRunning) }
        switch last?.step {
        case .noLibrary(let path)? where !FileManager.default.fileExists(atPath: path): return .pin(.noLibrary(path: path))
        // Long enough to be read.
        case .agentUnreachable? where inAgent == nil || Date().timeIntervalSince(last!.at) < 4: return .pin(.agentUnreachable)
        case .noLibrary?, .agentUnreachable?, .stillRunning?, .blocked?, nil: return .pin(pinTries.failed > 0 ? .wrong : .first)
        case let step?: return .pin(step)
        }
    }

    /// One round for each action of the owner. When a signature fails, the card says why. Nothing is
    /// tried again without a new Approve.
    private func askAndSign(_ job: Job, trouble first: SignTrouble?, ended: EndedFlag, tries: SigningTries) async -> CardEnd {
        var trouble = first, pin: (step: PINStep, at: Date)?
        // Kept for a card that asks again after another step.
        var before: SignTrouble?
        var loaded = false
        while true {
            var review = review(job.r, seen: job.seen, relay: job.relay)
            if ended.changed { review.refuse(.changed) }
            let phase: RequestPhase
            if let why = review.refusal {
                phase = why == .changed ? .changed : .refused
            } else if let trouble {
                phase = .signFailed(trouble)
            } else if let key = job.key {
                let last = pin
                phase = await blocking { self.phase(key, after: last) }
            } else {
                phase = .refused
            }
            /// No answer: what the history says about it.
            func unanswered() -> CardEnd {
                if review.refusal != nil { return .timedOut(review, .refused, nil) }
                if case .noYubiKey = phase { return .timedOut(review, .noYubiKey, nil) }
                if phase == .pin(.blocked) { return .timedOut(review, .noMorePINs, nil) }
                switch trouble {
                case .noTouch?: return .timedOut(review, .noTouch, nil)
                case let t?: return .timedOut(review, .failed, CardText.signing(t, relay: job.relay.name, .mac).fact)
                case nil: return .timedOut(review, .noAnswer, nil)
                }
            }
            guard ended.value == nil, job.seen.deadline.timeIntervalSinceNow > Self.minCardTime else { return unanswered() }

            var card = card(job, review, phase)
            card.notSigned = before
            card.pins = store.pins
            if review.unknownHostKey != nil, phase == .notReady { card.trust = trust(job) }
            let (answer, moved) = await ask(card, key: job.key, after: pin)
            // The request ended while the owner answered: no signature, and no PIN try.
            if ended.value != nil { return unanswered() }
            switch answer {
            case .denied: return .denied(review)
            case .timedOut:
                if moved || (ended.changed && review.refusal == nil) { continue }
                return unanswered()
            case .pin(let text):
                guard case .pin(let step) = phase, step.hasField else { return unanswered() }
                if let err = await blocking({ self.pinTries.attempt { self.loadYubiKey(text, self.agent.socketPath) } }) {
                    pin = (YubiKeyLoader.step(after: err), Date())
                    continue
                }
                pin = nil
                loaded = true
                // The card with the PIN has no switch and no Approve. Only a request with nothing to
                // look at needs neither.
                if !review.signsAfterPIN(deniedMinutesAgo: job.deniedMinutesAgo) { continue }
            case .approved:
                guard phase == .notReady || trouble != nil else { return unanswered() }
            }
            guard let key = job.key else { return unanswered() }
            // The checks again: the owner can have trusted the host, or the key was revoked.
            review = self.review(job.r, seen: job.seen, relay: job.relay)
            if review.refusal != nil { continue }
            let duration = review.time(picked: approver.pickedDuration())
            let start = Date(), sign = tries.start(), now = review
            show(job, now, .waitingForOwner(signsWith(key)), picked: duration) { if $0 == .cancel { sign.finish(.canceled) } }
            // Nobody waits for this thread: an agent cannot take back what it asks the YubiKey.
            let work = { [self] in
                do {
                    sign.finish(.signed(try signature(job, key: key, review: now, duration: duration, sign)))
                } catch {
                    sign.finish(.failed(error))
                }
            }
            DispatchQueue.global().async(execute: DispatchWorkItem(block: work))
            trouble = nil
            switch await sign.value() {
            case .signed(let sig):
                let time = now.durations.isEmpty ? nil : duration
                return .signed(sig, (time.map { " for \(Review.durationLabel($0))" } ?? "") + (loaded ? " (YubiKey loaded)" : ""), seconds: time)
            case .canceled:
                // Canceled by the owner, or by the end of the time.
                if key.isEnclave || job.seen.deadline.timeIntervalSinceNow > Self.minCardTime { continue }
                return .timedOut(now, .noTouch, nil)
            case .failed(let error):
                let e = error as? KeyError
                if e?.canceled == true { continue }
                let why = e?.trouble ?? .other("\(error)")
                // A YubiKey that forgot its PIN refuses to sign at once. Loading it with the PIN fixes
                // that. One that was pulled out needs its PIN too, when it is back.
                if !key.isEnclave, why == .noTouch, !loaded || !yubiKeyPlugged(),
                   !yubiKeyPlugged() || (pinTries.mayTry && Date().timeIntervalSince(start) < shortestTouchWait) {
                    pin = (.reload, Date())
                    before = why
                    loaded = false
                } else {
                    trouble = why
                }
            }
        }
    }

    /// Asks the owner. While the card needs the YubiKey or its PIN, a second look ends the question
    /// when that changes: then `moved` is true.
    private func ask(_ card: DeskCard, key: DeskStore.DeskKey?, after pin: (step: PINStep, at: Date)?) async -> (DeskAnswer, moved: Bool) {
        let watches: Bool
        switch card.phase {
        case .noYubiKey, .pin: watches = true
        default: watches = false
        }
        guard watches, let key else { return (await blocking { self.approver.ask(card) }, false) }
        let watcher = Task { () -> Bool in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(keyCheckEvery * 1_000_000_000))
                if Task.isCancelled { return false }
                if await blocking({ self.phase(key, after: pin) }) != card.phase {
                    guard !Task.isCancelled else { return false }
                    approver.dismiss()
                    return true
                }
            }
            return false
        }
        let answer = await blocking { self.approver.ask(card) }
        watcher.cancel()
        // A late dismiss() must not reach the next question.
        return (answer, await watcher.value)
    }

    /// What the sheet "Trust this host key" does with the name.
    private func trust(_ job: Job) -> (String) throws -> Review {
        { [self] text in
            let name = try TrustedHosts.typedName(text)
            guard let fp = review(job.r, seen: job.seen, relay: job.relay).unknownHostKey else { return review(job.r, seen: job.seen, relay: job.relay) }
            try store.updateHosts { $0.trust(fp, as: name, relay: job.relay.name) }
            store.log(.trusted, name)
            return review(job.r, seen: job.seen, relay: job.relay)
        }
    }

    /// What Approve sends: a signature over the data, or for a certificate method (`yk-ca`) the
    /// certificate for the time picked on the card, signed by the same key.
    private func signature(_ job: Job, key: DeskStore.DeskKey, review: Review, duration: Int?, _ prompt: SigningTry) throws -> Data {
        let sign: (Data) throws -> Data = { [self] bytes in
            guard key.isEnclave else { return try agent.sign(key: key.blob, data: bytes) }
            let ctx = makeContext()
            guard prompt.begin(ctx) else { throw KeyError("The request ended.", canceled: true) }
            let reason = CardText.promptReason(review, picked: duration)
            if let enclaveSign { return try enclaveSign(key.name, bytes, reason, ctx) }
            do {
                let sig = try store.enclaveSign(key.name, bytes, reason: reason, context: ctx)
                store.noteKeyWorks(key)
                return sig
            } catch var e as KeyError {
                // Touch ID says nothing about a key that the login password guards.
                if key.protection == .password { e.trouble = nil }
                throw e
            }
        }
        guard let ca = Checks.check(for: key.name) as? SSHCertCheck else { return try sign(job.data) }
        return try ca.certificate(request: job.r, data: job.data, relayName: job.relay.name, duration: duration, caKey: key.blob, sign: sign)
    }
}
#endif
