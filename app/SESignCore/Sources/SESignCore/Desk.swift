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
    public static func isPluggedIn() -> Bool {
        guard let match = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else { return false }
        // idVendor is not a key IOUSBHostDevice matches on directly: it must go in IOPropertyMatch.
        match[kIOPropertyMatchKey] = ["idVendor": 0x1050]
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        let dev = IOIteratorNext(it)
        if dev != 0 { IOObjectRelease(dev); return true }
        return false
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

    private func save<T: Encodable>(_ name: String, _ v: T) throws {
        let url = dir.appendingPathComponent(name)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(v).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Mac Secure Enclave signing keys

    func enclaveURL(_ name: String) -> URL { dir.appendingPathComponent("enclave-\(name).key") }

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
        let k = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
        let url = enclaveURL(name)
        try k.dataRepresentation.write(to: url, options: .atomic)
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

    /// Returns one log line per request it handled.
    public func pollOnce() async -> [String] {
        var log: [String] = []
        for relay in store.relays {
            let client = RelayClient(relay: relay, signer: transport, session: session)
            await reportPresence(client, relay: relay, log: &log)
            let pending: [SignRequest]
            do { pending = try await client.pending() } catch {
                reachable[relay.rk] = false
                log.append("\(relay.name): \(error)")
                continue
            }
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
                var pins = store.pins
                pins[fp] = name
                guard (try? store.savePins(pins)) != nil else { return nil }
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
