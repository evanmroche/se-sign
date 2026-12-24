#if os(macOS)
import Darwin
import Foundation

/// Writes to the YubiKey's PIV slots 9a, 9c, and 9d with the `ykman` CLI (yubikey-manager):
/// checks that a slot is empty, makes a key with a certificate in it, and deletes one.
///
/// - Only the commands in `DeskKeyRules.ykmanArgsAllowed` run, each in its exact shape: never
///   `piv reset`, never another slot, never a PIN or management key in the arguments.
/// - Every operation first reads the serial of the one YubiKey plugged in (`ykman list --serials`),
///   and sends each of its `piv` commands to that YubiKey only (`ykman --device SERIAL ...`).
///   With two YubiKeys, or none with a serial, it refuses.
/// - A delete first reads the slot's public key (`piv keys export SLOT -`), and refuses unless it
///   is the key keys.json holds for that name.
/// - The PIN never goes into the arguments or the environment. ykman runs in a new session with
///   no controlling terminal, so its hidden PIN prompt (Python getpass) reads stdin. The desk
///   writes the PIN to stdin through a pipe.
/// - The management key must be the default one or PIN-protected. ykman tries those itself. When
///   it asks for a custom management key, the desk refuses.
public enum YubiKeyManager {
    /// For tests: the ykman to run.
    public static var override: String?

    /// $SESIGN_YKMAN, else Homebrew's ykman. nil when none is installed.
    public static var ykman: String? {
        if let o = override { return o }
        let env = ProcessInfo.processInfo.environment["SESIGN_YKMAN"].map { [$0] } ?? []
        return (env + ["/opt/homebrew/bin/ykman", "/usr/local/bin/ykman"])
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static let missing = "ykman is not installed. Install it with: brew install ykman"

    /// The number of Yubico USB devices plugged in. Tests replace it.
    public static var usbDeviceCount: () -> Int = YubiKeyLoader.pluggedInCount

    /// The YubiKey and slot that one operation acts on, after the checks.
    public struct Target: Equatable {
        public let slot: KeyNames.YubiKeySlot
        public let serial: String
        /// The SHA256 fingerprint of the key in the slot (the same as in keys.json).
        public let fingerprint: String
    }

    /// Runs ykman with `args`, and `pin` (if any) on stdin. Returns the exit code and the output
    /// (stdout and stderr together).
    static func run(_ args: [String], pin: String? = nil, timeout: TimeInterval = 90) -> (code: Int32, output: String) {
        guard DeskKeyRules.ykmanArgsAllowed(args) else { return (-1, "refused: ykman \(args.prefix(3).joined(separator: " "))") }
        guard let path = ykman else { return (-1, missing) }
        // Two lines: ykman can ask for the PIN twice in one command (a PIN-protected management
        // key, then the PIN for the key). It stops at the first wrong PIN, so a typo costs one try.
        let input = pin.map { Data(($0 + "\n" + $0 + "\n").utf8) } ?? Data()
        return spawn(path, args, stdin: input, timeout: timeout)
    }

    /// `ykman --device SERIAL <args>`: the command goes to that YubiKey only.
    static func run(on serial: String, _ args: [String], pin: String? = nil, timeout: TimeInterval = 90) -> (code: Int32, output: String) {
        run(["--device", serial] + args, pin: pin, timeout: timeout)
    }

    /// A child that exits before it reads stdin must not kill the desk with SIGPIPE. Set once.
    /// se-sign-desk also sets it at its start.
    private static let ignoreSIGPIPE: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    static func spawn(_ path: String, _ args: [String], stdin input: Data, timeout: TimeInterval) -> (code: Int32, output: String) {
        let r = execute(path, args, env: ProcessInfo.processInfo.environment, stdin: input, timeout: timeout)
        return (r.code, r.output)
    }

    struct Execution {
        var code: Int32
        /// stdout and stderr together.
        var output: String
        var timedOut = false
        /// False when the child did not start, or died before it could read all of `stdin`.
        var inputTaken = true
    }

    /// posix_spawn with POSIX_SPAWN_SETSID: the child has no controlling terminal, so a prompt
    /// for a hidden value reads stdin instead of /dev/tty. Only fds 0-2 reach the child. After
    /// `timeout`, the child and its own children die: one of them can hold the output pipe open.
    static func execute(_ path: String, _ args: [String], env: [String: String], stdin input: Data, timeout: TimeInterval) -> Execution {
        _ = ignoreSIGPIPE
        let end = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1_000_000_000)
        /// Milliseconds up to the timeout, 0 when it is over.
        func left() -> Int32 {
            let now = DispatchTime.now().uptimeNanoseconds
            return now >= end ? 0 : Int32(clamping: (end - now) / 1_000_000 + 1)
        }
        var inFDs: [Int32] = [-1, -1], outFDs: [Int32] = [-1, -1]
        guard pipe(&inFDs) == 0 else { return Execution(code: -1, output: "pipe failed", inputTaken: false) }
        guard pipe(&outFDs) == 0 else {
            close(inFDs[0]); close(inFDs[1])
            return Execution(code: -1, output: "pipe failed", inputTaken: false)
        }
        // Another child of this process must not hold these pipes open.
        for fd in inFDs + outFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_adddup2(&fa, inFDs[0], 0)
        posix_spawn_file_actions_adddup2(&fa, outFDs[1], 1)
        posix_spawn_file_actions_adddup2(&fa, outFDs[1], 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Default signals: a child would inherit the ignored SIGPIPE.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF))
        var all = ~sigset_t(0)
        posix_spawnattr_setsigdefault(&attr, &all)
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for p in argv { free(p) }
            for p in envp { free(p) }
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &fa, &attr, argv, envp)
        close(inFDs[0])
        close(outFDs[1])
        guard rc == 0 else {
            close(inFDs[1]); close(outFDs[0])
            return Execution(code: -1, output: "cannot run \(path): \(String(cString: strerror(rc)))", inputTaken: false)
        }
        let child = pid
        // The whole PIN, or none: on a failed write the child dies before stdin closes, so ykman
        // never reads a cut PIN (a cut PIN would cost a PIN try).
        var writeError: Int32 = 0
        input.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
            guard let base = buf.baseAddress else { return }
            var off = 0
            while off < buf.count {
                let n = write(inFDs[1], base + off, buf.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 {
                    writeError = n < 0 ? errno : EIO
                    return
                }
                off += n
            }
        }
        // The child leads its own process group (SETSID), and it is not waited for yet, so the
        // group ID cannot belong to another process.
        func killAll() {
            kill(-child, SIGKILL)
            kill(child, SIGKILL)
        }
        if writeError != 0 { killAll() }
        close(inFDs[1])
        var timedOut = false
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            var p = pollfd(fd: outFDs[0], events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, left())
            if ready < 0 && errno == EINTR { continue }
            if ready == 0 {
                timedOut = true
                break
            }
            let n = read(outFDs[0], &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            out.append(contentsOf: chunk[0..<n])
        }
        close(outFDs[0])
        var status: Int32 = 0
        // The output ended, but the child may still run.
        while !timedOut {
            let w = waitpid(child, &status, WNOHANG)
            if w == child || (w == -1 && errno != EINTR) { break }
            if left() == 0 { timedOut = true } else { usleep(5000) }
        }
        if timedOut {
            killAll()
            while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        }
        // WIFEXITED / WEXITSTATUS: macros Swift does not import.
        let code: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        let text = String(decoding: out, as: UTF8.self)
        let name = URL(fileURLWithPath: path).lastPathComponent
        if writeError != 0 {
            return Execution(code: -1, output: text + "\ncould not write the PIN to \(name): \(String(cString: strerror(writeError)))", inputTaken: false)
        }
        if timedOut { return Execution(code: -1, output: text + "\n\(name) timed out after \(Int(timeout)) s", timedOut: true) }
        return Execution(code: code, output: text)
    }

    /// The serial of the one YubiKey plugged in. Refuses with two YubiKeys, or with none that
    /// has a serial. Needs no PIN.
    public static func serial() throws -> String {
        guard ykman != nil else { throw DeskKeyRules.Refusal(missing) }
        return try DeskKeyRules.singleSerial(list: run(["list", "--serials"], timeout: 30), usbDevices: usbDeviceCount())
    }

    /// The one YubiKey plugged in, when its `slot` holds the key `expectedBlob` (the SSH blob in
    /// keys.json). With `serial`, it must also be that YubiKey. Needs no PIN.
    public static func target(_ slot: KeyNames.YubiKeySlot, expectedBlob: Data, serial wanted: String?) throws -> Target {
        let serial = try Self.serial()
        if let wanted, wanted != serial {
            throw DeskKeyRules.Refusal("The YubiKey plugged in (serial \(serial)) is not the one you confirmed (serial \(wanted)). Nothing changed.")
        }
        let export = run(on: serial, ["piv", "keys", "export", slot.slot, "-"], timeout: 30)
        if let r = DeskKeyRules.slotKeyRefusal(export: export, expectedBlob: expectedBlob, slot: slot.slot, serial: serial) { throw r }
        let fp = (try? SSHPublicKey(blob: expectedBlob))?.fingerprint ?? "?"
        return Target(slot: slot, serial: serial, fingerprint: fp)
    }

    /// What `slot` of YubiKey `serial` holds. Unknown when ykman is missing or a check fails for
    /// another reason.
    public static func slotState(_ slot: String, serial: String) -> DeskKeyRules.SlotState {
        guard ykman != nil else { return .unknown(missing) }
        let key = run(on: serial, ["piv", "keys", "info", slot], timeout: 30)
        let cert = run(on: serial, ["piv", "certificates", "export", slot, "-"], timeout: 30)
        return DeskKeyRules.slotState(keyInfo: key, certExport: cert)
    }

    /// The error for a failed write: a clear refusal for a custom management key, else ykman's last line.
    static func failure(_ step: String, _ r: (code: Int32, output: String)) -> DeskKeyRules.Refusal {
        if DeskKeyRules.needsCustomManagementKey(r.output) {
            return .init("The YubiKey uses a custom management key. SE Sign does not ask for it. Use ykman yourself, or make the management key PIN-protected (ykman piv access change-management-key --protect).")
        }
        let last = DeskKeyRules.lastLine(r.output)
        return .init("\(step) failed: \(last.isEmpty ? "ykman exit \(r.code)" : last)")
    }

    /// Makes a P-256 key in an empty `slot` (PIN once, touch always), and a self-signed
    /// certificate for it: libykcs11, and so the ssh-agent, shows only a slot with a certificate.
    /// The certificate step signs with the new key, so the YubiKey blinks for a touch.
    /// Returns the new key's uncompressed point. Every command goes to YubiKey `serial`, and the
    /// serial is checked again first.
    /// The caller checks the PIN first (`DeskKeyManager.createOnYubiKey`): a wrong PIN here would
    /// fail only at the certificate step, and leave a key with no certificate in the slot.
    public static func create(_ slot: KeyNames.YubiKeySlot, pin: String, serial wanted: String) throws -> Data {
        let serial = try Self.serial()
        guard serial == wanted else {
            throw DeskKeyRules.Refusal("The YubiKey plugged in (serial \(serial)) is not the one checked before (serial \(wanted)). Nothing changed.")
        }
        switch slotState(slot.slot, serial: serial) {
        case .empty: break
        case .occupied(let why): throw DeskKeyRules.Refusal("Slot \(slot.slot) is not empty (\(why)). SE Sign creates keys only in an empty slot.")
        case .unknown(let why): throw DeskKeyRules.Refusal("Cannot check that slot \(slot.slot) is empty: \(why)")
        }
        let tmp = DeskKeyRules.tempPEM()
        defer { try? FileManager.default.removeItem(at: tmp) }
        let gen = run(on: serial, ["piv", "keys", "generate", "--algorithm", "ECCP256", "--pin-policy", "ONCE", "--touch-policy", "ALWAYS",
                       slot.slot, tmp.path], pin: pin)
        guard gen.code == 0 else { throw failure("Making the key", gen) }
        guard let pem = try? String(contentsOf: tmp, encoding: .utf8), let point = DeskKeyRules.p256Point(fromPEM: pem) else {
            throw DeskKeyRules.Refusal("ykman made a key in \(slot.slot), but its public key is not P-256.")
        }
        let cert = run(on: serial, ["piv", "certificates", "generate", "--subject", DeskKeyRules.certificateSubject(slot), slot.slot, tmp.path], pin: pin)
        guard cert.code == 0 else {
            throw DeskKeyRules.Refusal("\(failure("Making the certificate", cert).description) The key is in slot \(slot.slot) without a certificate, so the ssh-agent does not show it. To use the slot again: ykman --device \(serial) piv keys delete \(slot.slot) (YubiKey 5.7+), or ykman --device \(serial) piv certificates generate --subject 'CN=SE Sign \(slot.name)' \(slot.slot) <public key>.")
        }
        return point
    }

    /// Deletes the certificate and then the key in the target's slot, on the target's YubiKey
    /// only. Right before, it checks again that this YubiKey is the only one and that the slot
    /// holds `expectedBlob`. Returns a note for the owner: on firmware before 5.7 the key cannot
    /// be deleted and stays in the slot, hidden. Throws when nothing was deleted.
    public static func delete(_ target: Target, expectedBlob: Data, pin: String) throws -> String {
        guard ykman != nil else { throw DeskKeyRules.Refusal(missing) }
        let t = try self.target(target.slot, expectedBlob: expectedBlob, serial: target.serial)
        let slot = t.slot
        let cert = run(on: t.serial, ["piv", "certificates", "delete", slot.slot], pin: pin)
        let certGone = cert.code == 0 || cert.output.lowercased().contains("no certificate")
        guard certGone else { throw failure("Deleting the certificate", cert) }
        let key = run(on: t.serial, ["piv", "keys", "delete", slot.slot], pin: pin)
        if key.code == 0 { return "Deleted the key and its certificate from YubiKey slot \(slot.slot)." }
        if key.output.lowercased().contains("no key") { return "Deleted the certificate from slot \(slot.slot). The slot held no key." }
        if DeskKeyRules.keyDeleteUnsupported(key.output) {
            return "Deleted the certificate from slot \(slot.slot). This YubiKey cannot delete keys (that needs firmware 5.7), so the key stays in the slot. SE Sign and the ssh-agent no longer show it."
        }
        return "Deleted the certificate from slot \(slot.slot), but not the key (\(DeskKeyRules.lastLine(key.output))). The key stays in the slot, hidden from the ssh-agent."
    }
}
#endif
