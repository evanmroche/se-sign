#if os(macOS)
import Darwin
import Foundation

/// Runs the command line tools of the desk: ykman, ssh-add, git, and the build of an update.
public enum ToolRunner {
    /// The most output that `run` keeps by default.
    public static let outputLimit = 1 << 20
    /// How long a process that the tool left behind may hold the output open.
    static let lingerTime: TimeInterval = 5

    public struct Result {
        /// The exit code, or 128 and the signal that stopped the tool. -1: see `startError`.
        public internal(set) var code: Int32
        /// The signal that stopped the tool. 0: it ended by itself.
        public internal(set) var signal: Int32 = 0
        /// stdout, and stderr unless it was dropped.
        public internal(set) var output = Data()
        /// The output passed the limit: its start is gone.
        public internal(set) var isCut = false
        public internal(set) var timedOut = false
        /// Why the tool did not start.
        public internal(set) var startError: String?
        /// Why the tool did not take all of its input. It was stopped then.
        public internal(set) var inputError: String?
    }

    /// A child that exits before it reads its input must not kill the desk with SIGPIPE. Set once.
    /// agent-sign-desk also sets it at its start.
    private static let ignoreSIGPIPE: Void = { _ = signal(SIGPIPE, SIG_IGN) }()

    /// True when the child ended. It stays a zombie, so its process ID and its group ID cannot
    /// belong to another process until `run` reaps it.
    private static func hasEnded(_ child: pid_t) -> Bool {
        var info = siginfo_t()
        while waitid(P_PID, id_t(child), &info, WEXITED | WNOHANG | WNOWAIT) != 0 {
            if errno != EINTR { return true }
        }
        return info.si_signo != 0
    }

    /// Runs `path` and waits for it. The child gets only the descriptors 0 to 2, default signals,
    /// and its own session. It has no controlling terminal, so a prompt for a hidden value reads
    /// `stdin`, not /dev/tty.
    ///
    /// - `stdin`: small, because the call writes all of it before it reads any output. Empty: the
    ///   tool reads /dev/null.
    /// - `timeout`: after it, the tool and every process in its group die. `termGrace` over 0: they
    ///   get SIGTERM first, and SIGKILL that many seconds later.
    /// - `stderr` false: stderr goes to /dev/null.
    /// - `limit`: the call keeps only the last `limit` bytes of the output. `echo` also copies all
    ///   of it to this process's stdout as it comes.
    public static func run(_ path: String, _ args: [String], env: [String: String], cwd: String? = nil,
                           stdin input: Data = Data(), timeout: TimeInterval, termGrace: TimeInterval = 0,
                           stderr: Bool = true, limit: Int = outputLimit, echo: Bool = false) -> Result {
        _ = ignoreSIGPIPE
        func after(_ seconds: TimeInterval) -> UInt64 {
            DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        }
        let end = after(timeout)
        var inFDs: [Int32] = [-1, -1], outFDs: [Int32] = [-1, -1]
        guard input.isEmpty || pipe(&inFDs) == 0 else {
            return Result(code: -1, startError: "pipe: \(String(cString: strerror(errno)))")
        }
        guard pipe(&outFDs) == 0 else {
            let why = String(cString: strerror(errno))
            for fd in inFDs where fd >= 0 { close(fd) }
            return Result(code: -1, startError: "pipe: \(why)")
        }
        // Another child of this process must not hold these pipes open.
        for fd in inFDs + outFDs where fd >= 0 { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        if input.isEmpty {
            posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        } else {
            posix_spawn_file_actions_adddup2(&fa, inFDs[0], 0)
        }
        posix_spawn_file_actions_adddup2(&fa, outFDs[1], 1)
        if stderr {
            posix_spawn_file_actions_adddup2(&fa, outFDs[1], 2)
        } else {
            posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        }
        if let cwd { posix_spawn_file_actions_addchdir_np(&fa, cwd) }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Default signals: a child would inherit the ignored SIGPIPE, and the signals that this
        // thread blocks.
        let flags = POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attr, Int16(flags))
        var all = ~sigset_t(0), none = sigset_t(0)
        posix_spawnattr_setsigdefault(&attr, &all)
        posix_spawnattr_setsigmask(&attr, &none)

        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var child: pid_t = 0
        let rc = posix_spawn(&child, path, &fa, &attr, argv, envp)
        if inFDs[0] >= 0 { close(inFDs[0]) }
        close(outFDs[1])
        defer { close(outFDs[0]) }
        guard rc == 0 else {
            if inFDs[1] >= 0 { close(inFDs[1]) }
            return Result(code: -1, startError: "cannot run \(path): \(String(cString: strerror(rc)))")
        }

        var r = Result(code: -1)
        // The child leads its own group (SETSID), and this call reaps it only at the end. So the
        // group ID cannot belong to another process.
        func signalAll(_ sig: Int32) { kill(-child, sig) }
        if !input.isEmpty {
            // All of the input, or none: on a failed write the child dies before stdin closes, so it
            // never acts on a cut PIN (a cut PIN would cost a PIN try).
            if let e = writeAll(input, to: inFDs[1]) {
                r.inputError = String(cString: strerror(e))
                signalAll(SIGKILL)
            }
            close(inFDs[1])
        }

        /// The time for SIGKILL, once it is set.
        var killAt = UInt64.max
        var closed = false, ended = false
        var chunk = [UInt8](repeating: 0, count: 65536)
        while !(closed && ended) {
            if !ended, hasEnded(child) {
                ended = true
                killAt = min(killAt, after(lingerTime))
            }
            let now = DispatchTime.now().uptimeNanoseconds
            if !ended, !r.timedOut, now >= end {
                r.timedOut = true
                killAt = after(termGrace)
                if termGrace > 0 { signalAll(SIGTERM) }
            }
            if now >= killAt || (r.timedOut && termGrace <= 0) { break }
            if closed {
                usleep(5000)
                continue
            }
            // Wakes at once for output, and often enough to see the end of the child and the times above.
            var p = pollfd(fd: outFDs[0], events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, ended ? 20 : 100) > 0 else { continue }
            let n = read(outFDs[0], &chunk, chunk.count)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 {
                closed = true
                continue
            }
            if echo { _ = chunk.withUnsafeBytes { write(1, $0.baseAddress, n) } }
            r.output.append(contentsOf: chunk[0..<n])
            if r.output.count > limit {
                r.output.removeFirst(r.output.count - limit)
                r.isCut = true
            }
        }
        // A process that is still there: it ran out of time, or it held the output open.
        if r.timedOut || !closed || !ended { signalAll(SIGKILL) }
        var status: Int32 = 0
        while waitpid(child, &status, 0) == -1 && errno == EINTR {}
        // WIFEXITED / WEXITSTATUS: macros Swift does not import.
        r.signal = status & 0x7f
        r.code = r.signal == 0 ? (status >> 8) & 0xff : 128 + r.signal
        return r
    }

    /// nil, or the errno of a failed write.
    private static func writeAll(_ data: Data, to fd: Int32) -> Int32? {
        data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return n < 0 ? errno : EIO }
                off += n
            }
            return nil
        }
    }
}
#endif
