import Darwin
import Foundation
import Observation

/// A web server started from a pane (e.g. `npm run dev` on port 3000), to offer
/// "Open in pane".
struct DevServer: Identifiable, Equatable, Sendable {
    var paneID: UUID
    var port: UInt16
    var process: String
    var id: String { "\(paneID.uuidString)-\(port)" }
    var url: String { "http://localhost:\(port)" }
    var label: String { "localhost:\(port)" }
}

/// Finds TCP ports that processes started in each pane listen on, every few seconds.
@MainActor @Observable
final class DevServerMonitor {
    static let shared = DevServerMonitor()

    /// Listening servers by pane.
    private(set) var servers: [UUID: [DevServer]] = [:]
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var isScanning = false
    nonisolated private static let interval: TimeInterval = 4
    /// Agents and tools that listen on ports of their own, which aren't pages to open.
    nonisolated private static let ignoredProcesses: Set<String> = ["claude", "codex", "gemini", "Nems", "ssh", "mosh-server", "code", "Cursor"]

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            MainActor.assumeIsolated { DevServerMonitor.shared.scan() }
        }
        timer?.tolerance = 1
        scan()
    }

    func servers(inPane id: UUID) -> [DevServer] { servers[id] ?? [] }

    func servers(inWorkspace id: UUID) -> [DevServer] {
        guard let workspace = AppModel.shared.state.workspaces.first(where: { $0.id == id }) else { return [] }
        var seen = Set<UInt16>()
        return workspace.tabs.flatMap(\.root.panes).flatMap { servers[$0.id] ?? [] }
            .filter { seen.insert($0.port).inserted }
            .sorted { $0.port < $1.port }
    }

    private func scan() {
        guard !isScanning else { return }
        let pids = TerminalRegistry.shared.sessionPIDs
        guard !pids.isEmpty else {
            if !servers.isEmpty { servers = [:] }
            return
        }
        isScanning = true
        Task.detached(priority: .utility) {
            let found = Self.listeningServers(sessions: pids)
            await MainActor.run {
                let monitor = DevServerMonitor.shared
                monitor.isScanning = false
                if monitor.servers != found { monitor.servers = found }
            }
        }
    }

    nonisolated private static func listeningServers(sessions: [UUID: Int32]) -> [UUID: [DevServer]] {
        var result: [UUID: [DevServer]] = [:]
        for (pane, root) in sessions where root > 0 {
            var found: [DevServer] = []
            var seenPorts = Set<UInt16>()
            for pid in descendants(of: root) {
                let name = processName(pid)
                guard !ignoredProcesses.contains(name) else { continue }
                for port in listeningPorts(pid) where seenPorts.insert(port).inserted {
                    found.append(DevServer(paneID: pane, port: port, process: name))
                }
            }
            if !found.isEmpty { result[pane] = found.sorted { $0.port < $1.port } }
        }
        return result
    }

    /// The process's children, their children, and so on (not the process itself).
    nonisolated private static func descendants(of root: pid_t) -> [pid_t] {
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

    nonisolated private static func processName(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return "" }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// TCP ports `pid` listens on.
    nonisolated private static func listeningPorts(_ pid: pid_t) -> [UInt16] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let filled = descriptors.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard filled > 0 else { return [] }
        var ports: [UInt16] = []
        for descriptor in descriptors.prefix(Int(filled) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let infoSize = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, infoSize) == infoSize,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            let port = UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport))
            if port > 0 { ports.append(port) }
        }
        return ports
    }
}
