import Foundation
import Darwin

/// A child process attached to a pseudo-terminal.
struct PTYProcess {
    let pid: pid_t
    /// Master side of the pty, non-blocking with close-on-exec set.
    let master: Int32

    enum SpawnError: Error, CustomStringConvertible {
        case forkpty(Int32)
        var description: String {
            switch self {
            case .forkpty(let code): "forkpty failed: \(String(cString: strerror(code)))"
            }
        }
    }

    /// Starts `executable` with `arguments` (including argv[0]) on a new pty.
    static func spawn(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String,
        columns: UInt16,
        rows: UInt16
    ) throws -> PTYProcess {
        // Everything the child needs is prepared before fork: between fork and exec only
        // async-signal-safe calls are allowed, so no Swift allocation happens there.
        let path = strdup(executable)
        let cwd = strdup(workingDirectory)
        let home = strdup(NSHomeDirectory())
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            free(path); free(cwd); free(home)
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        var master: Int32 = -1
        let pid = forkpty(&master, nil, nil, &size)
        if pid < 0 {
            throw SpawnError.forkpty(errno)
        }
        if pid == 0 {
            // Child. The server ignores SIGPIPE; shells and their children expect the default.
            signal(SIGPIPE, SIG_DFL)
            signal(SIGCHLD, SIG_DFL)
            // Nor does it want the server's ignored SIGHUP, or the signals its (dispatch)
            // thread blocks: closing a pane, or stopping a scheduled run, must reach it.
            signal(SIGHUP, SIG_DFL)
            var none = sigset_t()
            sigemptyset(&none)
            sigprocmask(SIG_SETMASK, &none, nil)
            if chdir(cwd) != 0 { _ = chdir(home) }
            execve(path, &argv, &envp)
            _exit(127)
        }

        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        let fdFlags = fcntl(master, F_GETFD)
        _ = fcntl(master, F_SETFD, fdFlags | FD_CLOEXEC)
        return PTYProcess(pid: pid, master: master)
    }

    func resize(columns: UInt16, rows: UInt16) {
        var size = winsize(ws_row: rows, ws_col: columns, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, TIOCSWINSZ, &size)
    }

    /// Current size of the terminal as the kernel knows it.
    func size() -> (columns: UInt16, rows: UInt16) {
        var size = winsize()
        _ = ioctl(master, TIOCGWINSZ, &size)
        return (size.ws_col, size.ws_row)
    }

    /// Process group currently in the foreground of the terminal.
    func foregroundProcessGroup() -> pid_t? {
        let group = tcgetpgrp(master)
        return group > 0 ? group : nil
    }

    /// Hangs up the whole process group, as a terminal window closing would.
    func hangUp() {
        killpg(pid, SIGHUP)
        kill(pid, SIGHUP)
    }
}

/// Process details read through libproc.
enum ProcessInspector {
    static func name(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func currentDirectory(of pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Processes in a process group (the terminal's foreground job).
    static func processes(inGroup group: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(group), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return Array(pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size)).filter { $0 > 0 }
    }

    /// A process's command-line arguments (argv), via `KERN_PROCARGS2`.
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        // Layout: argc (Int32), the executable path, NUL padding, then argc NUL-terminated args.
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < Int(argc), index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }

    /// The user's login shell from the password database, falling back to zsh.
    static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if !path.isEmpty, FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }
}
