#if os(macOS)
import AppKit
import Foundation
import SESignCore

// se-sign-desk: the Mac as a second SE Sign signer, with the YubiKey (design: "Several signer
// devices"). It signs only through the owner's ssh-agent, after a dialog and a touch.
//   se-sign-desk pair '<sesign://pair link>' [--device mac-desk] [--no-enclave] [--no-yubikey]
//       pairs the YubiKey keys in the agent (yk-git, yk-login) and the Mac's own Secure Enclave
//       keys (mac-git, mac-login, made once, Touch ID on each use)
//   se-sign-desk run              poll every paired relay and ask, with a menu bar icon (the
//                                 LaunchAgent runs this)
//   se-sign-desk show             show the window of the running desk (opening the app does this)
//   se-sign-desk list             paired relays and keys
//   se-sign-desk forget <relay>   forget a paired relay here (run `se-sign unpair mac-desk` there)
//   se-sign-desk trust <SHA256:fp> <name>   name a host key for yk-login requests

// ssh-add's askpass helper (YubiKeyLoader): print the PIN that the desk wrote to our stdin.
// ssh-add starts us with SESIGN_ASKPASS=1 and its own stdin, which is the desk's pipe.
if ProcessInfo.processInfo.environment["SESIGN_ASKPASS"] == "1" {
    if let line = readLine(strippingNewline: true) { print(line) }
    exit(0)
}

// One line at a time to the log, even when stdout is a file (the LaunchAgent's log).
setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let store = DeskStore()
/// The ssh-agent that holds the YubiKey. In order: $SESIGN_DESK_AGENT, the macOS ssh-agent that
/// launchd starts for the login session, then $SSH_AUTH_SOCK and launchctl's value. A relay
/// socket is never used: with SSH_AUTH_SOCK pointed at a local relay (se-sign-mac on), the desk
/// would send each request back to the relay that asked for it.
let sock: String = {
    let env = ProcessInfo.processInfo.environment
    if let s = env["SESIGN_DESK_AGENT"], !s.isEmpty { return s }
    if let s = launchdAgentSocket() { return s }
    for s in [env["SSH_AUTH_SOCK"] ?? "", launchctlGetenv("SSH_AUTH_SOCK")] where !s.isEmpty && !isRelaySocket(s) {
        return s
    }
    return ""
}()

/// The macOS ssh-agent socket: /private/var/run/com.apple.launchd.*/Listeners, owned by this user.
func launchdAgentSocket() -> String? {
    let dir = "/private/var/run"
    let fm = FileManager.default
    guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
    for n in names.sorted() where n.hasPrefix("com.apple.launchd.") {
        let path = "\(dir)/\(n)/Listeners"
        var st = stat()
        if lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() { return path }
    }
    return nil
}

func launchctlGetenv(_ name: String) -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = ["getenv", name]
    let out = Pipe()
    p.standardOutput = out
    try? p.run()
    p.waitUntilExit()
    return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

/// True for an SE Sign relay's agent socket (the default path, or any socket named agent.sock in
/// a se-sign folder).
func isRelaySocket(_ path: String) -> Bool {
    let p = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    return p.hasSuffix("/agent.sock") && p.contains("se-sign")
}

func die(_ s: String) -> Never {
    FileHandle.standardError.write(Data("se-sign-desk: \(s)\n".utf8))
    exit(1)
}

func pair(_ link: String, device: String, enclave: Bool, yubikey: Bool) async {
    let l: PairingLink
    do { l = try PairingLink(link) } catch { die("\(error)") }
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
    if enclave {
        for name in ["mac-git", "mac-login"] {
            do {
                let k = try store.keys.first(where: { $0.name == name && $0.isEnclave }) ?? store.makeEnclaveKey(name)
                stored.append(k)
                print("key \(name): \((try? SSHPublicKey(line: k.line))?.fingerprint ?? "?") (Mac Secure Enclave, Touch ID)")
            } catch {
                print("key \(name): not made (\(error))")
            }
        }
    }
    guard !stored.isEmpty else { die("no keys to pair: plug in the YubiKey, or let the Mac make its own (omit --no-enclave)") }
    var keys: [String: String] = [:]
    for k in stored { keys[k.name] = k.line }
    do {
        let t = try store.transport()
        let res = try await RelayClient(relay: l.relay, signer: t).pair(code: l.code, device: device, apnsToken: "",
                                                                         apnsEnv: "development", keys: keys,
                                                                         transportKey: t.publicPoint!)
        guard res.rk == l.relay.rk else { die("the relay answered with another identity") }
        try store.saveRelays(store.relays.filter { $0.rk != l.relay.rk } + [l.relay])
        try store.saveKeys(stored)
        // The window and the menu show this name.
        try? Data(device.utf8).write(to: store.dir.appendingPathComponent("device"), options: .atomic)
        print("paired \(l.name) (rk \(res.rk)) as \(device), keys: \(stored.map(\.name).joined(separator: ", "))")
    } catch {
        die("\(error)")
    }
}

/// Polls every paired relay. `onPoll` gets each poll's log lines and which relays answered.
func run(onPoll: @escaping @Sendable ([String], [String: Bool]) -> Void) async {
    // With no agent, the Mac's own keys still work. YubiKey requests then fail with a reason.
    let t: TransportSigner
    do { t = try store.transport() } catch { die("\(error)") }
    print("YubiKey agent: \(sock.isEmpty ? "none" : sock)")
    let desk = DeskSigner(store: store, agent: AgentClient(socketPath: sock), approver: PanelApprover(), transport: t)
    print("se-sign-desk: watching \(store.relays.map(\.name).joined(separator: ", "))")
    while true {
        // An update holds the gate while it replaces the app: no poll, so no card, meanwhile.
        if PollGate.shared.enterPoll() {
            let lines = await desk.pollOnce()
            PollGate.shared.leavePoll()
            for line in lines { print(line) }
            onPoll(lines, desk.reachable)
        }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }
}

/// The LaunchAgent's label, which is also the app's bundle identifier.
let launchAgentLabel = "se-sign.desk"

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
    submenu("SE Sign Desk", [("Quit SE Sign Desk", #selector(NSApplication.terminate(_:)), "q")])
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
    let app = NSApplication.shared
    app.mainMenu = deskMainMenu()
    app.setActivationPolicy(.accessory)
    if Bundle.main.bundleIdentifier == nil,
       let icon = NSImage(contentsOf: store.dir.appendingPathComponent("SESign.icns")) {
        app.applicationIconImage = icon
    }
    UserDefaults.standard.register(defaults: [Theme.showMenuBarIconKey: true, Theme.showDetailsKey: false,
                                              Updater.autoKey: false])
    // Before the first poll: an updated app that keeps failing to reach a relay rolls back.
    let rolledBack = UpdateWorker.noteLaunch(installed: Bundle.main.bundleURL)
    // After a rollback, no poll (and no approval card) until the restart.
    if rolledBack { _ = PollGate.shared.tryHold() }
    let state = DeskState(store: store)
    let updater = Updater()
    let window = DeskWindowController(state: state, updater: updater)
    let menu = MenuBarController(state: state, updater: updater, iconDir: store.dir, openWindow: { window.show() })
    let delegate = DeskAppDelegate(onReopen: { window.show() })
    let notice = DeskNotice.Listener(onShow: { window.show() })
    app.delegate = delegate
    Task.detached {
        await run(onPoll: { lines, reachable in
            Task { @MainActor in
                state.record(lines, reachable: reachable)
                updater.notePoll(reachable: reachable)
            }
        })
    }
    updater.start()
    if rolledBack {
        // Once the run loop runs, so the restart can quit this copy.
        Task { @MainActor in updater.restartAfterRollback() }
    }
    if showWindow { window.show() }
    // The delegate is weak in NSApplication: keep it, the menu, the listener, and the updater alive.
    withExtendedLifetime((delegate, menu, notice, updater)) { app.run() }
    exit(0)
}

/// True when Finder, Spotlight, or `open` started the app: in its bundle, with no arguments,
/// no terminal, and launchd as the parent (Launch Services starts apps that way). A script that
/// runs `se-sign-desk` with no arguments gets the usage text.
let openedAsApp = args.isEmpty && Bundle.main.bundleIdentifier != nil && isatty(STDIN_FILENO) == 0 && getppid() == 1

switch openedAsApp ? "show" : args.first {
case "pair":
    guard args.count >= 2 else { die("usage: se-sign-desk pair '<link>' [--device name]") }
    var device = "mac-desk"
    if let i = args.firstIndex(of: "--device"), i + 1 < args.count { device = args[i + 1] }
    await pair(args[1], device: device, enclave: !args.contains("--no-enclave"), yubikey: !args.contains("--no-yubikey"))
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
        if !showAndFocusRunningCopy(wait: 8) { print("SE Sign Desk is starting. Open it again in a moment.") }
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
        let ok = PanelApprover().ask(sample, request: req, timeout: 60)
        print(ok ? "answer: Approve" : "answer: Deny")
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
                        rows: [.init("lock.open.fill", "Allows", "New SSH logins until the time ends"),
                               .init("terminal", "Caller", "se-sign < se-sign-unlock, as agent", .vmSays)],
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
        if let d = await DeskCardRenderer.png(v, mode: mode, hint: hint, showDetails: details) {
            try? d.write(to: URL(fileURLWithPath: out).appendingPathComponent(name))
            print("wrote \(out)/\(name)")
        }
    }
case "list":
    for r in store.relays { print("relay \(r.name)  \(r.url.absoluteString)  rk \(r.rk)") }
    for k in store.keys {
        print("key   \(k.name)  \((try? SSHPublicKey(line: k.line))?.fingerprint ?? "?")  \(k.isEnclave ? "Mac Secure Enclave (Touch ID)" : "YubiKey via ssh-agent")")
    }
case "forget":
    guard args.count == 2 else { die("usage: se-sign-desk forget <relay name>") }
    do { try store.saveRelays(store.relays.filter { $0.name != args[1] }) } catch { die("\(error)") }
    print("forgot \(args[1]). On that VM, run: sudo se-sign unpair mac-desk")
case "trust":
    guard args.count == 3, args[1].hasPrefix("SHA256:") else { die("usage: se-sign-desk trust SHA256:<fp> <name>") }
    var p = store.pins
    p[args[1]] = args[2]
    do { try store.savePins(p) } catch { die("\(error)") }
    print("trusted \(args[1]) as \(args[2])")
default:
    print("usage: se-sign-desk pair '<link>' [--device name] [--no-enclave] [--no-yubikey] | run | show | list | forget <relay> | trust SHA256:<fp> <name>")
    exit(args.isEmpty ? 0 : 1)
}
#endif
