import Darwin

/// Pauses a session's processes while its closed tab can still be brought back, so an
/// agent in it stops working the moment the tab closes, and resumes them on undo.
enum SessionFreezer {
    /// Stops the shell, then everything it started. Returns the processes it stopped, in
    /// order; ones that were stopped already (a job suspended with ⌃Z) are left out, so
    /// `thaw` doesn't wake them.
    static func freeze(shell: pid_t) -> [pid_t] {
        guard shell > 0, !isStopped(shell), kill(shell, SIGSTOP) == 0 else { return [] }
        var stopped = [shell]
        var seen: Set<pid_t> = [shell]
        // The shell is stopped first so it can't start more; a child forking while we
        // list them is caught by the next pass.
        for _ in 0..<3 {
            let new = descendants(of: shell).filter { !seen.contains($0) }
            guard !new.isEmpty else { break }
            for pid in new {
                seen.insert(pid)
                if !isStopped(pid), kill(pid, SIGSTOP) == 0 { stopped.append(pid) }
            }
        }
        return stopped
    }

    /// Resumes what `freeze` stopped: the children first, the shell last, so the shell
    /// never sees a child as suspended.
    static func thaw(_ pids: [pid_t]) {
        for pid in pids.reversed() { kill(pid, SIGCONT) }
    }

    private static func isStopped(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        return info.pbi_status == 4 // SSTOP
    }

    /// The process's children, their children, and so on (not the process itself).
    private static func descendants(of root: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue = [root]
        while let pid = queue.popLast(), result.count < 500 {
            var children = [pid_t](repeating: 0, count: 256)
            let count = proc_listchildpids(pid, &children, Int32(children.count * MemoryLayout<pid_t>.size))
            guard count > 0 else { continue }
            for child in children.prefix(Int(count)) where child > 0 {
                result.append(child)
                queue.append(child)
            }
        }
        return result
    }
}
