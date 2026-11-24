import Foundation
import Darwin
import NemsRemote

/// What the remote host keeps on disk, in its own folder of the data directory:
///
/// - `identity.key`: the Mac's private key (owner-only file permissions)
/// - `remote.json`: the Mac's id, whether remote access is on, the port, the relay
/// - `devices.json`: paired devices (public keys only)
/// - `overview.json`: the last layout from the app, for while it is closed
/// - `log.jsonl`: the remote activity log
final class RemoteStore {
    // Only ever add optional fields: a file that doesn't decode means a new Mac id, and
    // every paired device would have to pair again.
    struct Config: Codable {
        var macID = UUID()
        /// On this network: listening over TCP and Bonjour.
        var isEnabled = false
        /// From anywhere, set once someone with Pro chose. Nil follows `isEnabled`, so
        /// nothing turns on for a Mac that had access off.
        var anywhereEnabled: Bool?
        var port: UInt16?
        /// Access from anywhere, through the relay; nil for the local network only.
        var relay: RelayConfig?

        var isAnywhereOn: Bool { anywhereEnabled ?? isEnabled }
    }

    /// This Mac on the relay. The refresh token is a secret, kept with the private key
    /// under the same owner-only permissions.
    struct RelayConfig: Codable, Equatable {
        var url: URL
        /// The relay's REGISTRATION_KEY, needed to register.
        var registrationKey: String?
        /// Set once registered.
        var hostID: String?
        var refreshToken: String?
        /// Relay device id → the paired device it turned out to be, so removing a
        /// device on the Mac also removes it on the relay.
        var devices: [String: UUID]?
    }

    let directory: URL
    let identity: RemoteIdentity
    var config: Config { didSet { save(config, to: "remote.json") } }
    var devices: [RemoteDevice] { didSet { save(devices, to: "devices.json") } }
    private(set) var log: [RemoteLogEntry]
    static let logLimit = 2000

    init(directory: URL) {
        self.directory = directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        chmod(directory.path, 0o700)

        let keyURL = directory.appending(path: "identity.key")
        if let raw = try? Data(contentsOf: keyURL), let saved = try? RemoteIdentity(rawRepresentation: raw) {
            identity = saved
        } else {
            identity = RemoteIdentity()
            FileManager.default.createFile(atPath: keyURL.path, contents: identity.rawRepresentation, attributes: [.posixPermissions: 0o600])
        }
        config = Self.load(Config.self, from: directory.appending(path: "remote.json")) ?? Config()
        devices = Self.load([RemoteDevice].self, from: directory.appending(path: "devices.json")) ?? []
        log = Self.loadLog(directory.appending(path: "log.jsonl"))
        // Nobody is connected right after a start.
        for index in devices.indices { devices[index].isConnected = false }
        save(config, to: "remote.json")
    }

    var savedOverview: RemoteOverview? {
        Self.load(RemoteOverview.self, from: directory.appending(path: "overview.json"))
    }

    func saveOverview(_ overview: RemoteOverview) {
        save(overview, to: "overview.json")
    }

    func append(_ entry: RemoteLogEntry) {
        log.append(entry)
        let url = directory.appending(path: "log.jsonl")
        guard let line = try? JSONEncoder.nemsRemote.encode(entry) else { return }
        if log.count > Self.logLimit + Self.logLimit / 4 {
            // Rewrite now and then, keeping the newest.
            log.removeFirst(log.count - Self.logLimit)
            let all = log.compactMap { try? JSONEncoder.nemsRemote.encode($0) }
            try? Data(all.map { $0 + Data("\n".utf8) }.joined()).write(to: url, options: .atomic)
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(line + Data("\n".utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: url.path, contents: line + Data("\n".utf8), attributes: [.posixPermissions: 0o600])
        }
    }

    func clearLog() {
        log.removeAll()
        try? FileManager.default.removeItem(at: directory.appending(path: "log.jsonl"))
    }

    private func save<T: Encodable>(_ value: T, to name: String) {
        guard let data = try? JSONEncoder.nemsRemote.encode(value) else { return }
        let url = directory.appending(path: name)
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    private static func load<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.nemsRemote.decode(type, from: data)
    }

    private static func loadLog(_ url: URL) -> [RemoteLogEntry] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let entries = data.split(separator: 0x0A).compactMap { try? JSONDecoder.nemsRemote.decode(RemoteLogEntry.self, from: Data($0)) }
        return Array(entries.suffix(logLimit))
    }
}
