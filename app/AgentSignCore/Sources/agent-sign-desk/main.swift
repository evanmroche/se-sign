#if os(macOS)
import AppKit
import Foundation
import AgentSignCore
import AgentSignDeskUI

// agent-sign-desk: the Mac as a second Agent Sign signer, with the YubiKey (design: "Several signer
// devices"). It signs only through the owner's ssh-agent, after a dialog and a touch.
//   agent-sign-desk pair '<agentsign://pair link>' [--device mac-desk] [--no-enclave] [--no-yubikey] [--allow-password]
//       pairs the YubiKey keys in the agent (yk-git, yk-login) and the Mac's own Secure Enclave
//       keys (mac-git, mac-login, made once, Touch ID on each use; with --allow-password, the
//       login password when Touch ID cannot be used)
//   agent-sign-desk run              poll every paired relay and ask, with a menu bar icon (the
//                                 LaunchAgent runs this)
//   agent-sign-desk show             show the window of the running desk (opening the app does this)
//   agent-sign-desk list             paired relays and keys
//   agent-sign-desk forget <relay | rk>   forget a paired relay here, and ask it to remove this Mac
//   agent-sign-desk trust <SHA256:fp> <name>   name a host key for yk-login requests
//   agent-sign-desk key new <login|git> [label] [--allow-password]   make a Mac Secure Enclave key (mac-login-<label>)
//   agent-sign-desk key delete <mac-name> --confirm <mac-name>   delete a Mac Secure Enclave key
//   agent-sign-desk key add <yk-name>                      add a YubiKey key the agent shows
//   agent-sign-desk key remove <yk-name> --confirm <yk-name>     stop using a YubiKey key (it stays on the YubiKey)
//   agent-sign-desk key create <yk-name>                   make a key in an empty YubiKey slot (PIN on stdin)
//   agent-sign-desk key delete <yk-name> --confirm <yk-name> --from-yubikey --allow-yubikey-delete
//                                                       delete a key from the YubiKey (PIN on stdin)
//   agent-sign-desk key sync                               send the key set to every paired relay again
//   agent-sign-desk update           the version and the state of every part: relays, this Mac, iPhone
//   agent-sign-desk update now       ask the running desk to update every part
//   agent-sign-desk update retry <part>   try one part again now
//   agent-sign-desk phone                 how the iPhone gets a new version
//   agent-sign-desk phone channel <xcode|testflight>
//   agent-sign-desk phone key <AuthKey_ID.p8>   seal the App Store Connect key for uploads on this Mac
//   agent-sign-desk phone key --remove    delete that key from this Mac
//   agent-sign-desk phone upload          send the built app to TestFlight now (Touch ID)

// ssh-add's askpass helper (YubiKeyLoader): print the PIN that the desk wrote to our stdin.
// ssh-add starts us with AGENT_SIGN_ASKPASS=1 and its own stdin, which is the desk's pipe.
if ProcessInfo.processInfo.environment["AGENT_SIGN_ASKPASS"] == "1" {
    if let line = readLine(strippingNewline: true) { print(line) }
    exit(0)
}

// A child or an agent that closes its end early must not kill the desk in the middle of an
// approval: the write then fails with an error instead. Before any thread starts.
signal(SIGPIPE, SIG_IGN)
// One line at a time to the log, even when stdout is a file (the LaunchAgent's log).
setvbuf(stdout, nil, _IOLBF, 0)
// launchd never rotates the LaunchAgent's log, and starts a desk that fails again and again.
DeskLog.trim(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/agent-sign-desk.log").path)
let args = Array(CommandLine.arguments.dropFirst())
/// Safe from any thread: it holds only the path of its folder, and each write takes the lock in it.
nonisolated(unsafe) let store = DeskStore()
RelayClient.appVersion = ReleaseVersion.app.text
/// The ssh-agent that holds the YubiKey. In order: $AGENT_SIGN_DESK_AGENT, the macOS ssh-agent that
/// launchd starts for the login session, then $SSH_AUTH_SOCK and launchctl's value. A relay
/// socket is never used: with SSH_AUTH_SOCK pointed at a local relay (agent-sign-mac on), the desk
/// would send each request back to the relay that asked for it.
let sock: String = {
    let env = ProcessInfo.processInfo.environment
    if let s = env["AGENT_SIGN_DESK_AGENT"], !s.isEmpty { return s }
    if let s = launchdAgentSocket() { return s }
    for s in [env["SSH_AUTH_SOCK"] ?? "", launchctlGetenv("SSH_AUTH_SOCK")] where !s.isEmpty && !isRelaySocket(s) {
        return s
    }
    return ""
}()

/// The macOS ssh-agent socket: /private/var/run/com.apple.launchd.*/Listeners, owned by this user.
func launchdAgentSocket() -> String? {
    // macOS before 26.4 keeps the folder in /private/tmp. Any user can write there, so the folder
    // and the socket must both be this user's own, and neither may be a link.
    let fm = FileManager.default
    for dir in ["/private/var/run", "/private/tmp"] {
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
        for n in names.sorted() where n.hasPrefix("com.apple.launchd.") {
            let folder = "\(dir)/\(n)", path = "\(folder)/Listeners"
            var d = stat(), s = stat()
            if lstat(folder, &d) == 0, (d.st_mode & S_IFMT) == S_IFDIR, d.st_uid == getuid(),
               lstat(path, &s) == 0, (s.st_mode & S_IFMT) == S_IFSOCK, s.st_uid == getuid() { return path }
        }
    }
    return nil
}

func launchctlGetenv(_ name: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["getenv", name]
    let out = Pipe()
    p.standardOutput = out
    do { try p.run() } catch { return "" }
    p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

/// True for an Agent Sign relay's agent socket (the default path, or any socket named agent.sock in
/// a agent-sign folder).
func isRelaySocket(_ path: String) -> Bool {
    let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return p.hasSuffix("/agent.sock") && p.contains("agent-sign")
}

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data("agent-sign-desk: \(s)\n".utf8))
    exit(1)
}

func pair(_ link: String, device: String, enclave: Bool, yubikey: Bool, allowPassword: Bool) async {
    let l: PairingLink
    do { l = try PairingLink(link) } catch { die("\(error)") }
    // Before any key is made and before the one-time code goes out.
    let paired: [Relay]
    do { paired = try store.relaysForWrite() } catch { die("\(error)") }
    if let r = DeskKeyRules.pairingRefusal(name: l.name, rk: l.relay.rk, paired: paired) { die(r.description) }
    // A keys.json that cannot be read stops the pairing: it must not be replaced with less.
    let existing: [DeskStore.DeskKey]
    do { existing = try store.keysForWrite() } catch { die("\(error)") }
    var stored: [DeskStore.DeskKey] = []
    // YubiKey keys from the agent, if one is plugged in and loaded.
    if yubikey, !sock.isEmpty, let ids = try? AgentClient(socketPath: sock).identities() {
        for (name, id) in DeskKeys.pick(from: ids).sorted(by: { $0.key < $1.key }) {
            guard let k = try? SSHPublicKey(blob: id.blob) else { continue }
            stored.append(.init(name: name, line: k.line(comment: "yubikey-\(name)"), source: .agent))
            print("key \(name): \(k.fingerprint) (YubiKey, \(id.comment))")
        }
    }
    if yubikey && stored.isEmpty { print("no YubiKey keys in the agent (plug it in, then add it with ssh-add -s <PKCS#11 library>)") }
    // The Mac's own Secure Enclave keys, made once and kept.
    // The key files this run made. A pairing that fails before keys.json holds them destroys
    // them again, so no key file is left without a keys.json entry (a retry would skip it).
    // A file that existed before this run is never in this list.
    var madeFiles: [String] = []
    if enclave {
        for name in ["mac-git", "mac-login"] {
            do {
                // makeEnclaveKey refuses when the key file exists but keys.json lacks the key.
                let k: DeskStore.DeskKey
                if let old = existing.first(where: { $0.name == name && $0.isEnclave }) {
                    k = old
                } else {
                    k = try store.makeEnclaveKey(name, allowPassword: allowPassword)
                    madeFiles.append(name)
                }
                stored.append(k)
                print("key \(name): \((try? SSHPublicKey(line: k.line))?.fingerprint ?? "?") (Mac Secure Enclave, \(k.protectionText))")
            } catch {
                print("key \(name): not made (\(error))")
            }
        }
    }
    // Keys added since an earlier pairing (key new, key add) stay: every relay gets the same set.
    for k in existing where !stored.contains(where: { $0.name == k.name || $0.blob == k.blob }) {
        stored.append(k)
        print("key \(k.name): kept from keys.json")
    }
    // The keys this run adds to keys.json: the agent's YubiKey keys and the new Mac keys. The
    // others came from keys.json, and the merge below reads them again under the lock.
    let added = stored.filter { k in !existing.contains(where: { $0.name == k.name && $0.blob == k.blob }) }
    // Destroys the key files this run made, then stops.
    func fail(_ why: String) -> Never {
        for name in madeFiles {
            do {
                try store.destroyEnclaveKey(name)
                print("key \(name): deleted again, the pairing failed")
            } catch {
                print("key \(name): could not delete \(store.enclaveURL(name).path) (\(error)). Delete it by hand before you pair again.")
            }
        }
        die(why)
    }
    guard !stored.isEmpty else { fail("no keys to pair: plug in the YubiKey, or let the Mac make its own (omit --no-enclave)") }
    var keys: [String: String] = [:]
    for k in stored { keys[k.name] = k.line }
    let t: TransportSigner
    let rk: String
    let merged: [DeskStore.DeskKey]
    do {
        t = try store.transport()
        var relay = l.relay
        relay.device = device
        // A link without local= keeps the address that `agent-sign-desk local` set before.
        relay.localURL = l.local ?? store.relays.first { $0.rk == l.relay.rk }?.localURL
        // The one-time code goes over the main URL. The local URL gets it only after the relay
        // proved there, with its signature, that it owns that port: the code is sent once, and
        // a retry after a lost answer would fail anyway.
        let res: RelayClient.PairResult
        do {
            res = try await RelayClient(relay: relay, signer: t)
                .pair(code: l.code, device: device, apnsToken: "", apnsEnv: "development", keys: keys,
                      transportKey: t.publicPoint!)
        } catch let e as RelayError where e.unreachable && relay.localURL != nil {
            guard await RelayClient(relay: localOnly(relay), signer: t).provesKey() else { throw e }
            print("\(relay.url.host ?? "the main URL") cannot be reached: pairing through \(relay.localURL!.absoluteString)")
            res = try await RelayClient(relay: localOnly(relay), signer: t)
                .pair(code: l.code, device: device, apnsToken: "", apnsEnv: "development", keys: keys,
                      transportKey: t.publicPoint!)
        }
        rk = res.rk
        if let notice = res.updateNotice { print(notice) }
        guard rk == l.relay.rk else { fail("the relay answered with another identity") }
        // The local URL stays only when the relay answers through it with its signature.
        if relay.localURL != nil, let why = await probeLocal(relay, t) {
            print("local URL \(relay.localURL!.absoluteString) not kept: \(why)")
            relay.localURL = nil
        }
        do {
            try store.updateRelays { now in
                // Again under the lock: another pairing may have ended meanwhile.
                if let r = DeskKeyRules.pairingRefusal(name: relay.name, rk: relay.rk, paired: now) { throw r }
                return now.filter { $0.rk != relay.rk } + [relay]
            }
        } catch {
            // The relay holds this device already.
            await store.undoPairing(RelayClient(relay: relay, signer: t, useLocal: true))
            throw error
        }
        // Under the lock, keys.json as it is now: a key that the window added meanwhile stays,
        // and a key that the window deleted meanwhile stays deleted. Only this run's keys are
        // added; each replaces a key with the same name or blob.
        merged = try store.updateKeys { now in added + now.filter { k in !added.contains(where: { $0.name == k.name || $0.blob == k.blob }) } }
    } catch {
        fail("\(error)")
    }
    // keys.json holds the new key files now: from here on, they stay.
    // The window and the menu show this name.
    try? Data(device.utf8).write(to: store.dir.appendingPathComponent("device"), options: .atomic)
    print("paired \(l.name) (rk \(rk)) as \(device), keys: \(merged.map(\.name).joined(separator: ", "))")
    // The other relays get the same key set, and so does this one when keys.json changed
    // during the pairing.
    var sent: [String: String] = [:]
    for k in merged { sent[k.name] = k.line }
    if store.relays.count > 1 || sent != keys {
        print(await DeskKeyManager(store: store, agentSocket: sock, transport: { t }).sync().summary)
    }
}

/// Calls the relay through its local URL only. Returns nil when the relay works and proves its
/// key there, or the reason it does not.
func probeLocal(_ relay: Relay, _ t: TransportSigner) async -> String? {
    guard relay.localURL != nil else { return "no local URL" }
    return await RelayClient(relay: localOnly(relay), signer: t).problem()
}

/// The relay with its local URL as its only URL.
func localOnly(_ relay: Relay) -> Relay {
    var only = relay
    if let l = relay.localURL { only.url = l }
    only.localURL = nil
    return only
}

/// `agent-sign-desk local <relay> <url|off>`: sets or clears the loopback fallback of a relay
/// that runs on this Mac (design: "Offline fallback").
func localCommand(_ a: [String]) async {
    let usage = "usage: agent-sign-desk local <relay name or rk> <http://127.0.0.1:port | off>"
    guard a.count == 2 else { die(usage) }
    let relay: Relay
    do { relay = try DeskKeyRules.relay(a[0], in: store.relays) } catch { die("\(error)") }
    var changed = relay
    if a[1] == "off" {
        changed.localURL = nil
    } else {
        do { changed.localURL = try Relay.checkLocalURL(a[1]) } catch { die("\(error)") }
        let t: TransportSigner
        do { t = try store.transport() } catch { die("\(error)") }
        if let why = await probeLocal(changed, t) { die("\(a[1]) did not answer as \(relay.name): \(why)") }
    }
    var found = false
    do {
        try store.updateRelays { rs in
            rs.map { r in
                var r = r
                if r.rk == relay.rk {
                    r.localURL = changed.localURL
                    found = true
                }
                return r
            }
        }
    } catch { die("\(error)") }
    guard found else { die("\(relay.name) is no longer paired") }
    print(changed.localURL.map { "\(relay.name): falls back to \($0.absoluteString) when \(relay.url.host ?? "the main URL") cannot be reached" }
          ?? "\(relay.name): no local fallback")
}

/// The YubiKey PIN for `key create` and `key delete --from-yubikey`: from the terminal without
/// echo, or one line of stdin. Never from the arguments.
func readPIN(_ prompt: String = "YubiKey PIN: ") -> String {
    if isatty(STDIN_FILENO) != 0 {
        guard let p = getpass(prompt) else { die("no PIN") }
        return String(cString: p)
    }
    return readLine(strippingNewline: true) ?? ""
}

/// The value after `flag`, or nil.
func option(_ flag: String, in a: [String]) -> String? {
    guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
    return a[i + 1]
}

/// `agent-sign-desk key ...`: add and delete single keys, then sync every paired relay.
func keyCommand(_ a: [String]) async {
    let usage = """
    usage: agent-sign-desk key new <login|git> [label] [--allow-password]
           agent-sign-desk key delete <mac-name> --confirm <mac-name>
           agent-sign-desk key add <yk-name>
           agent-sign-desk key remove <yk-name> --confirm <yk-name>
           agent-sign-desk key create <yk-name>            (PIN on stdin)
           agent-sign-desk key delete <yk-name> --confirm <yk-name> --from-yubikey --allow-yubikey-delete   (PIN on stdin)
           agent-sign-desk key sync
    """
    guard a.count >= 1 else { die(usage) }
    let m = DeskKeyManager(store: store, agentSocket: sock, transport: { try store.transport() })
    let name = a.count >= 2 ? a[1] : ""
    let confirm = option("--confirm", in: a) ?? ""
    do {
        let out: DeskKeyManager.Outcome
        switch a[0] {
        case "new":
            guard let kind = KeyKind(rawValue: name) else { die(usage) }
            let label = a.count >= 3 && !a[2].hasPrefix("--") ? a[2] : ""
            if a.contains("--allow-password") { m.makeEnclaveKey = { try store.makeEnclaveKey($0, allowPassword: true) } }
            out = try await m.createMacKey(kind: kind, label: label)
        case "delete" where a.contains("--from-yubikey"):
            let allowed = a.contains("--allow-yubikey-delete")
            guard allowed else { die("add --allow-yubikey-delete to delete a key from the YubiKey") }
            if let r = DeskKeyRules.confirmationRefusal(typed: confirm, name: name) { die(r.description) }
            // Find the YubiKey and check its key before the PIN, and show both.
            let t = try m.yubiKeyDeleteTarget(name)
            FileHandle.standardError.write(Data("Deleting \(name) \(t.fingerprint) from slot \(t.slot.slot) of the YubiKey with serial \(t.serial). This cannot be undone.\n".utf8))
            out = try await m.deleteFromYubiKey(name, confirm: confirm, pin: readPIN("YubiKey \(t.serial) PIN: "), allowed: allowed, serial: t.serial)
        case "delete":
            out = try await m.deleteMacKey(name, confirm: confirm)
        case "add":
            out = try await m.addFromYubiKey(name)
        case "remove":
            out = try await m.removeYubiKeyKey(name, confirm: confirm)
        case "create":
            out = try await m.createOnYubiKey(name, pin: readPIN())
        case "sync":
            let r = await m.sync()
            print(r.summary)
            exit(r.failed.isEmpty ? 0 : 1)
        default:
            die(usage)
        }
        print(out.text)
        exit(out.ok && out.sync.failed.isEmpty ? 0 : 1)
    } catch {
        die("\(error)")
    }
}

/// Polls every paired relay every 2 seconds. `onPoll` gets what the desk did since the last call,
/// and which relays answered. Only this loop calls it, so the calls come in order.
func run(onPoll: @escaping @Sendable ([DeskEvent], [String: Bool]) -> Void) async {
    // With no agent, the Mac's own keys still work. YubiKey requests then fail with a reason.
    let t: TransportSigner
    do { t = try store.transport() } catch { die("\(error)") }
    print("YubiKey agent: \(sock.isEmpty ? "none" : sock)")
    let approver = PanelApprover(usesPassword: { name in store.keys.contains { $0.name == name && $0.protection == .password } })
    let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: approver, transport: t)
    // The desk holds the gate from the first look at a request to its answer. An update waits for
    // that, and while it replaces the app, the desk starts no poll and shows no card.
    desk.gate = (PollGate.shared.enterRequest, PollGate.shared.leaveRequest)
    print("agent-sign-desk: watching \(store.relays.map(\.name).joined(separator: ", "))")
    while true {
        desk.startPolls()
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let (events, reachable) = desk.takeResults()
        for e in events { print(e.line) }
        // Nothing to show until the first poll of a relay ends.
        if !reachable.isEmpty || store.relays.isEmpty { onPoll(events, reachable) }
    }
}

/// `agent-sign-desk update ...`: shows what the desk stored about the parts, or asks the desk to act.
@MainActor
func updateCommand(_ a: [String]) {
    let usage = "usage: agent-sign-desk update [now | retry <part>]"
    let r = FleetFiles.load(store.dir) ?? FleetPlan.Rollout()
    switch a.first {
    case nil:
        // The setting of the app, also when this command does not run in its bundle.
        let automatic = UserDefaults(suiteName: launchAgentLabel)?.bool(forKey: DeskSettings.autoKey) ?? UserDefaults.standard.bool(forKey: DeskSettings.autoKey)
        print(FleetPlan.report(r, automatic: automatic))
        if !deskRuns() { print("Agent Sign Desk does not run, so this is the last known state.") }
        return
    case "now" where a.count == 1:
        request(.all)
    case "retry" where a.count == 2:
        var copy = r
        guard FleetPlan.retry(a[1], in: &copy) else { die("no part with the name \(a[1]). The parts are: \(r.parts.map(\.handle).joined(separator: ", "))") }
        request(.retry(a[1]))
    default:
        die(usage)
    }
}

/// `agent-sign-desk phone ...`: how the iPhone gets a new version. No command here submits an app,
/// turns on automatic uploads, or prints the key.
@MainActor
func phoneCommand(_ a: [String]) {
    let usage = "usage: agent-sign-desk phone [channel <xcode|testflight> | key <AuthKey_ID.p8> | key --remove | upload]"
    var d = PhoneDelivery.load(store.dir)
    let key = UploadKey(dir: store.dir), part = FleetFiles.load(store.dir)?.parts.first { $0.id == FleetPlan.phoneID }
    do {
        switch (a.first, a.count) {
        case (nil, _):
            print("channel     \(d.readable ? d.channel.rawValue : PhoneDelivery.damaged.description)")
            print("upload key  \(key.exists ? "\(d.keyID), \(d.auto ? "sends without asking" : "Touch ID for each upload")" : "none")")
            if let part { print("iPhone      \(FleetPlan.label(part.version))  \(FleetPlan.words(part))") }
        case ("channel", 2):
            guard let c = PhoneDelivery.Channel(rawValue: a[1]) else { die(usage) }
            d.channel = c
            try d.save(store.dir)
            print(c == .xcode ? "This Mac installs the iPhone app with Xcode."
                : "This Mac sends the iPhone app to TestFlight. Install it over the app on the iPhone. Do not delete that app: its keys go with it.")
        case ("key", 2) where a[1] == "--remove":
            try key.forget()
            print("The upload key is gone from this Mac. Revoke it in App Store Connect too.")
        case ("key", 2):
            guard isatty(STDIN_FILENO) != 0 else { die("add the upload key at a terminal") }
            let file = URL(fileURLWithPath: a[1]), name = file.deletingPathExtension().lastPathComponent
            guard let pem = try? String(contentsOf: file, encoding: .utf8) else { die("cannot read \(a[1])") }
            func ask(_ what: String) -> String {
                print(what, terminator: " ")
                fflush(stdout)
                return (readLine() ?? "").trimmingCharacters(in: .whitespaces)
            }
            let id = name.hasPrefix("AuthKey_") ? String(name.dropFirst("AuthKey_".count)) : ask("Key ID:")
            try key.add(pem, id: id, issuer: ask("Issuer ID:"))
            print("This Mac encrypted the key \(id). Each upload needs Touch ID. Delete \(a[1]) now.")
        case ("upload", 1):
            if let why = d.cannotSend(key: key.exists, build: part?.build, runs: deskRuns()) { die(why) }
            request(.upload)
        default:
            die(usage)
        }
    } catch { die(UpdateError.text(error)) }
}

/// Leaves a request for the desk, which can also start later.
@MainActor
func request(_ r: FleetPlan.Request) {
    do { try FleetFiles.add(r, store.dir) } catch { die(UpdateError.text(error)) }
    print(deskRuns() ? "Asked Agent Sign Desk. To see the progress, run: agent-sign-desk update"
        : "Agent Sign Desk does not run. It takes this request when it starts.")
}

/// True while a desk holds the lock on store.dir/desk.lock.
@MainActor
func deskRuns() -> Bool {
    let fd = open(store.dir.appendingPathComponent("desk.lock").path, O_RDWR | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    return flock(fd, LOCK_SH | LOCK_NB) != 0
}

/// The LaunchAgent's label, which is also the app's bundle identifier.
let launchAgentLabel = "agent-sign.desk"

/// The open desk.lock. It stays open, so this copy holds the lock until it ends.
var deskLockFD: Int32 = -1

/// True when this copy took the lock on store.dir/desk.lock: only one desk runs at a time. It
/// tries for up to 5 s, so a restart can start before the old copy has quit.
@MainActor
func takeDeskLock() -> Bool {
    let fd = open(store.dir.appendingPathComponent("desk.lock").path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0 else { die("cannot open \(store.dir.path)/desk.lock: \(String(cString: strerror(errno)))") }
    let deadline = Date().addingTimeInterval(5)
    while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard Date() < deadline else {
            close(fd)
            return false
        }
        usleep(200_000)
    }
    deskLockFD = fd
    return true
}

/// Asks the running desk to show its window, then brings it to the front. True when it answered.
@MainActor
func showAndFocusRunningCopy(wait: TimeInterval) -> Bool {
    guard DeskNotice.showRunningCopy(wait: wait) else { return false }
    NSRunningApplication.runningApplications(withBundleIdentifier: launchAgentLabel)
        .first { $0.processIdentifier != getpid() }?.activate(options: [])
    return true
}

/// The app menu, Edit, and Window. An accessory app shows no menu bar, but the key
/// equivalents (Cmd-Q, Cmd-C, Cmd-A, Cmd-W) still work while its window is key.
@MainActor
func deskMainMenu() -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [(String, Selector, String)]) {
        let m = NSMenu(title: title)
        for (t, action, key) in items { m.addItem(NSMenuItem(title: t, action: action, keyEquivalent: key)) }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = m
        main.addItem(item)
    }
    submenu("Agent Sign Desk", [("Quit Agent Sign Desk", #selector(NSApplication.terminate(_:)), "q")])
    submenu("Edit", [("Copy", #selector(NSText.copy(_:)), "c"), ("Select All", #selector(NSText.selectAll(_:)), "a")])
    submenu("Window", [("Close", #selector(NSWindow.performClose(_:)), "w")])
    return main
}

/// Runs the desk as a menu bar app: the poll loop in the background, AppKit on the main thread.
/// It never shows in the Dock. The window shows at once with `showWindow` (the `show` path).
/// When another desk holds the lock, `show` shows that desk's window, and `run` ends with 1.
/// launchd starts `run` again after 10 seconds, so it takes over when the other copy quits.
@MainActor
func startApp(showWindow: Bool) -> Never {
    if !takeDeskLock() {
        if showWindow {
            _ = showAndFocusRunningCopy(wait: 1.5)
            exit(0)
        }
        print("another desk is running")
        exit(1)
    }
    // First of all, but after the lock: an updated app that fails in its start code, or that keeps
    // failing to reach a relay, rolls back. A copy that waits for the lock must not count.
    let rolledBack = UpdateWorker.noteLaunch(installed: Bundle.main.bundleURL)
    let app = NSApplication.shared
    app.mainMenu = deskMainMenu()
    app.setActivationPolicy(.accessory)
    if Bundle.main.bundleIdentifier == nil,
       let icon = NSImage(contentsOf: store.dir.appendingPathComponent("AgentSign.icns")) {
        app.applicationIconImage = icon
    }
    UserDefaults.standard.register(defaults: [DeskSettings.showMenuBarIconKey: true, DeskSettings.showDetailsKey: false,
                                              DeskSettings.autoKey: false, DeskSettings.allowYubiKeyDeleteKey: false])
    // Never on from an earlier run: the owner turns it on for each delete.
    DeskSettings.turnOffYubiKeyDelete()
    // After a rollback, no poll (and no approval card) until the restart.
    if rolledBack { _ = PollGate.shared.tryHold() }
    let state = DeskState(store: store, agentSocket: sock)
    let updater = Updater()
    let fleet = FleetState(worker: DeskFleet(store: store, updater: updater))
    updater.updateAll = { [unowned updater] in
        // The window warned the owner about a version that crashed before. The click is a Retry of it.
        if updater.crashedBefore != nil { fleet.retry(FleetPlan.deskID) }
        fleet.updateAll()
    }
    let feed = FleetFeed(model: state.model, updater: updater, fleet: fleet)
    let window = DeskWindowController(model: state.model)
    let menu = MenuBarController(model: state.model, iconDir: store.dir, openWindow: { window.show() })
    let delegate = DeskAppDelegate(onReopen: { window.show() })
    let notice = DeskNotice.Listener(onShow: { window.show() })
    app.delegate = delegate
    Task.detached {
        await run(onPoll: { events, reachable in
            Task { @MainActor in
                state.record(events, reachable: reachable)
                updater.notePoll(reachable: reachable)
            }
        })
    }
    updater.start()
    if rolledBack {
        // Once the run loop runs, so the restart can quit this copy.
        Task { @MainActor in updater.restartAfterRollback() }
    } else {
        fleet.start()
    }
    if showWindow { window.show() }
    // The delegate is weak in NSApplication: keep it and the others alive.
    withExtendedLifetime((delegate, menu, notice, state, updater, fleet, feed)) { app.run() }
    exit(0)
}

/// True when Finder, Spotlight, or `open` started the app: in its bundle, with no arguments,
/// no terminal, and launchd as the parent (Launch Services starts apps that way). A script that
/// runs `agent-sign-desk` with no arguments gets the usage text.
let openedAsApp = args.isEmpty && Bundle.main.bundleIdentifier != nil && isatty(STDIN_FILENO) == 0 && getppid() == 1

switch openedAsApp ? "show" : args.first {
case "pair":
    guard args.count >= 2 else { die("usage: agent-sign-desk pair '<link>' [--device name] [--no-enclave] [--no-yubikey] [--allow-password]") }
    var device = "mac-desk"
    if let i = args.firstIndex(of: "--device"), i + 1 < args.count { device = args[i + 1] }
    await pair(args[1], device: device, enclave: !args.contains("--no-enclave"), yubikey: !args.contains("--no-yubikey"),
               allowPassword: args.contains("--allow-password"))
case "run":
    // AppKit runs on the main thread for the menu, the window, and the approval card. The desk
    // polls in the background.
    startApp(showWindow: false)
case "show":
    // A desk is running (the LaunchAgent's): it shows its window, and this copy ends.
    if showAndFocusRunningCopy(wait: 1.5) { exit(0) }
    // The LaunchAgent is loaded but stopped (after Quit): start it, then show its window.
    if DeskNotice.startLaunchAgent(label: launchAgentLabel) {
        // Never a second desk next to the LaunchAgent's: two copies would show two cards.
        if !showAndFocusRunningCopy(wait: 8) { print("Agent Sign Desk is starting. Open it again in a moment.") }
        exit(0)
    }
    // No LaunchAgent: run the desk here.
    startApp(showWindow: true)
case "try":
    // Opens the real approval window with a sample request, and prints the answer. Signs nothing.
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let sample = Review(method: "yk-git", status: .approvable, kindLabel: "GIT SIGNATURE", icon: "signature", verb: "Sign commit",
                        title: "Sample request (signs nothing)",
                        rows: [.init("person.fill", "Author", "Ada Lovelace <ada@example.com>"),
                               .init("arrow.triangle.branch", "Repo", "github.com/example/project", .vmSays)],
                        body: [], unknownHostKey: nil, relayName: "build-vm")
    let req = try! JSONDecoder().decode(SignRequest.self, from: Data("""
    {"id":"sample","relay":"build-vm","rk":"","state":"pending","created":0,"expires":0,"key":"yk-git",
     "public_key":"","data":""}
    """.utf8))
    Thread.detachNewThread {
        switch PanelApprover().ask(sample, request: req, timeout: 60) {
        case .approved: print("answer: Approve")
        case .denied: print("answer: Deny")
        case .timedOut: print("no answer")
        }
        exit(0)
    }
    app.run()
case "preview":
    // Renders sample cards to PNG files, to see the window without a request.
    let out = args.count > 1 ? args[1] : "."
    let rows: [Review.Row] = [
        .init("person.fill", "Author", "Ada Lovelace <ada@example.com>"),
        .init("arrow.triangle.branch", "Repo", "github.com/example/project", .vmSays),
        .init("folder.fill", "Folder", "/home/agent/project", .vmSays),
        .init("terminal", "Caller", "git < bash < agent, as agent", .vmSays),
    ]
    let git = Review(method: "yk-git", status: .approvable, kindLabel: "GIT SIGNATURE", icon: "signature", verb: "Sign commit",
                     title: "Fix the pod timer drift", rows: rows, body: ["The timer now uses the monotonic clock."],
                     unknownHostKey: nil, relayName: "build-vm")
    let access = Review(method: "yk-ca", status: .approvable, kindLabel: "SSH ACCESS", icon: "clock.badge.checkmark",
                        verb: "SSH access", title: "SSH access for build-vm",
                        rows: [.init("lock.open.fill", "Allows", "New SSH logins until the time ends. One time: new SSH logins for 2 minutes. The server's session cap decides how long they stay open."),
                               .init("terminal", "Caller", "agent-sign < agent-sign-unlock, as agent", .vmSays)],
                        body: [], unknownHostKey: nil, relayName: "build-vm",
                        durations: SSHCertCheck(keyName: "yk-ca").durations)
    var refused = git
    refused.status = .refused("Payload does not match")
    // A git signature with a warning row (an extra header).
    var gitWarn = git
    gitWarn.rows.append(.init("exclamationmark.triangle.fill", "Header", "mergetag (1)", .warning))
    // An SSH login with every warning and danger row, and more plain rows than the compact view shows.
    let login = Review(method: "yk-login", status: .approvable, kindLabel: "SSH LOGIN", icon: "terminal", verb: "Log in",
                       title: "root@unknown host",
                       rows: [.init("person.fill", "User", "root"),
                              .init("key.fill", "Key", "yk-login"),
                              .init("number", "Session", "4f1c…a9e2", .mono),
                              .init("exclamationmark.shield.fill", "Host", "Unknown host key", .danger),
                              .init("key.horizontal", "Host key", "SHA256:q3Zx8kP1mNw2vR7tYb5cL0dF4gH6jK9sA1eU3iO8pQ", .danger),
                              .init("exclamationmark.triangle.fill", "Service", "sftp-connection", .warning),
                              .init("arrow.triangle.branch", "Path", "Through a forwarded agent", .danger),
                              .init("terminal", "Caller", "ssh < bash < agent, as agent", .vmSays)],
                       body: [], unknownHostKey: nil, relayName: "build-vm")
    let yk = "Approve, then touch the YubiKey."
    let cards: [(String, Review, DeskCardView.Mode, String, Bool)] = [
        ("desk-card-git.png", git, .ask, yk, false),
        ("desk-card-access.png", access, .ask, yk, false),
        ("desk-card-refused.png", refused, .refused("Payload does not match"), "", false),
        ("desk-card-pin.png", gitWarn, .pin("The YubiKey is not loaded. Enter its PIN to load it and approve."), "", false),
        ("desk-card-login.png", login, .ask, yk, false),
        ("desk-card-login-details.png", login, .ask, yk, true),
    ]
    for (name, v, mode, hint, details) in cards {
        if let d = DeskCardRenderer.png(v, mode: mode, hint: hint, showDetails: details) {
            try? d.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
            print("wrote \(out)/\(name)")
        }
    }
case "list":
    for r in store.relays {
        print("relay \(r.name)  \(r.url.absoluteString)  rk \(r.rk)\(r.localURL.map { "  local \($0.absoluteString)" } ?? "")\(r.keysStale == true ? "  (key changes not sent yet)" : "")")
    }
    for k in store.keys {
        print("key   \(k.name)  \((try? SSHPublicKey(line: k.line))?.fingerprint ?? "?")  \(k.isEnclave ? "Mac Secure Enclave (\(k.protectionText))" : "YubiKey via ssh-agent")")
    }
case "forget":
    guard args.count == 2 else { die("usage: agent-sign-desk forget <relay name or rk>") }
    do {
        let relay = try DeskKeyRules.relay(args[1], in: store.relaysForWrite())
        print(try await DeskKeyManager(store: store, agentSocket: sock, transport: { try store.transport() }).forget(relay))
    } catch { die("\(error)") }
case "key":
    await keyCommand(Array(args.dropFirst()))
case "local":
    await localCommand(Array(args.dropFirst()))
case "update":
    updateCommand(Array(args.dropFirst()))
case "phone":
    phoneCommand(Array(args.dropFirst()))
case "trust":
    guard args.count == 3, args[1].hasPrefix("SHA256:") else { die("usage: agent-sign-desk trust SHA256:<fp> <name>") }
    do {
        try store.updatePins { pins in
            var p = pins
            p[args[1]] = args[2]
            return p
        }
    } catch { die("\(error)") }
    print("trusted \(args[1]) as \(args[2])")
    // One host can have several keys. A second host under this name looks the same on a card.
    for (fp, name) in store.pins where name.lowercased() == args[2].lowercased() && fp != args[1] {
        print("note: \(fp) has the name \(name) too. If that is another host, give one of them another name.")
    }
default:
    print("usage: agent-sign-desk pair '<link>' [--device name] [--no-enclave] [--no-yubikey] [--allow-password] | run | show | list | forget <relay|rk> | local <relay|rk> <url|off> | trust SHA256:<fp> <name> | key new|delete|add|remove|create|sync ... | update [now | retry <part>] | phone [channel|key|upload] ...")
    exit(args.isEmpty ? 0 : 1)
}
#endif
