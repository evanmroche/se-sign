#if os(macOS)
import Foundation

/// The log file of the LaunchAgent. launchd never rotates it.
public enum DeskLog {
    static let max = 5_000_000
    static let keep = 1_000_000

    /// Cuts the log at `path` to about its last `keep` bytes, when it is over `max` and one of
    /// `outputs` writes to it. The file stays the same one, because launchd can hold it open. For
    /// a desk in a terminal, nothing changes. Call it before other code writes output.
    public static func trim(_ path: String, outputs: [Int32] = [STDOUT_FILENO, STDERR_FILENO]) {
        guard let f = FileHandle(forUpdatingAtPath: path) else { return }
        defer { try? f.close() }
        var log = stat()
        guard fstat(f.fileDescriptor, &log) == 0, (log.st_mode & S_IFMT) == S_IFREG, log.st_size > off_t(max) else { return }
        let writers = outputs.filter { fd in
            var s = stat()
            return fstat(fd, &s) == 0 && s.st_dev == log.st_dev && s.st_ino == log.st_ino
        }
        guard !writers.isEmpty else { return }
        do {
            try f.seek(toOffset: UInt64(log.st_size) - UInt64(keep))
            var tail = try f.readToEnd() ?? Data()
            // Start with a whole line.
            if let i = tail.firstIndex(of: 0x0A) { tail = Data(tail[(i + 1)...]) }
            try f.seek(toOffset: 0)
            try f.write(contentsOf: tail)
            try f.truncate(atOffset: UInt64(tail.count))
        } catch {
            print("cannot cut the log file: \(error.localizedDescription)")
        }
        // Without O_APPEND, the next line would go to the old end and leave a hole.
        for fd in writers { lseek(fd, 0, SEEK_END) }
    }
}
#endif
