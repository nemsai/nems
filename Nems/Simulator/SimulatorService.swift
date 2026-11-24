import Foundation

/// An iOS or iPadOS simulator installed with Xcode.
struct SimulatorDevice: Identifiable, Equatable, Sendable {
    enum Family: Sendable { case iPhone, iPad, other }

    let udid: String
    let name: String
    /// "Booted", "Shutdown", "Booting", "Shutting Down".
    let state: String
    /// "iOS 27.2".
    let runtime: String
    /// For sorting: 27.2 → [27, 2].
    let runtimeVersion: [Int]
    let family: Family

    var id: String { udid }
    var isBooted: Bool { state == "Booted" }
}

/// `xcrun simctl`, for what the public tool does: listing, booting, appearance and
/// screenshots. The screen and touches go through `NemsSimulatorBridge`.
enum SimulatorService {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The Xcode in use: `DEVELOPER_DIR`, else `xcode-select -p`. Nil without Xcode (the
    /// Command Line Tools alone have no simulator).
    static func developerDirectory() async -> String? {
        if let cached = await Cache.shared.developerDirectory { return cached }
        var path = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        if path == nil {
            let result = await run("/usr/bin/xcode-select", ["-p"])
            path = result.status == 0 ? result.output : nil
        }
        guard let path, path.hasSuffix("/Contents/Developer"), FileManager.default.fileExists(atPath: path) else { return nil }
        await Cache.shared.setDeveloperDirectory(path)
        return path
    }

    private actor Cache {
        static let shared = Cache()
        var developerDirectory: String?
        func setDeveloperDirectory(_ path: String) { developerDirectory = path }
    }

    /// The available iPhone and iPad simulators, newest runtime first.
    static func devices() async throws -> [SimulatorDevice] {
        let data = try await simctl(["list", "--json", "devices", "available"])
        guard let root = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
              let runtimes = root["devices"] as? [String: [[String: Any]]] else {
            throw Failure("simctl gave a list Nems can't read.")
        }
        var devices: [SimulatorDevice] = []
        for (runtimeID, entries) in runtimes {
            // com.apple.CoreSimulator.SimRuntime.iOS-27-2
            guard let last = runtimeID.split(separator: ".").last else { continue }
            let parts = last.split(separator: "-")
            guard let platform = parts.first, platform == "iOS" else { continue }
            let version = parts.dropFirst().compactMap { Int($0) }
            for entry in entries {
                guard let udid = entry["udid"] as? String, let name = entry["name"] as? String else { continue }
                let type = (entry["deviceTypeIdentifier"] as? String) ?? name
                let family: SimulatorDevice.Family = type.contains("iPad") ? .iPad : type.contains("iPhone") ? .iPhone : .other
                devices.append(SimulatorDevice(
                    udid: udid,
                    name: name,
                    state: entry["state"] as? String ?? "Shutdown",
                    runtime: "iOS " + version.map(String.init).joined(separator: "."),
                    runtimeVersion: version,
                    family: family
                ))
            }
        }
        return devices.sorted { a, b in
            if a.runtimeVersion != b.runtimeVersion { return b.runtimeVersion.lexicographicallyPrecedes(a.runtimeVersion) }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    /// Which simulator to show when none is named: one already booted, else the newest
    /// iPhone (the last in name order on the newest runtime: "iPhone 17 Pro Max" over
    /// "iPhone 16e").
    static func preferred(in devices: [SimulatorDevice]) -> SimulatorDevice? {
        if let booted = devices.first(where: { $0.isBooted && $0.family == .iPhone }) { return booted }
        let iPhones = devices.filter { $0.family == .iPhone }
        guard let newest = iPhones.first?.runtimeVersion else { return devices.first }
        let onNewest = iPhones.filter { $0.runtimeVersion == newest }
        // "iPhone 17 Pro" rather than the Max or the e, when there is one.
        return onNewest.first { $0.name.hasSuffix(" Pro") } ?? onNewest.last
    }

    /// The simulator a UDID or name means: an exact UDID or name, else the only one whose
    /// name contains it ("iPad Air"). On several runtimes, the newest.
    static func match(_ query: String, in devices: [SimulatorDevice]) throws -> SimulatorDevice {
        let query = query.trimmingCharacters(in: .whitespaces)
        if let exact = devices.first(where: { $0.udid.caseInsensitiveCompare(query) == .orderedSame }) { return exact }
        if let named = devices.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return named }
        let partial = devices.filter { $0.name.localizedCaseInsensitiveContains(query) }
        let names = Set(partial.map(\.name))
        if names.count == 1, let first = partial.first { return first }
        if partial.isEmpty {
            throw Failure("no simulator named “\(query)”. See them with: nems sim list")
        }
        throw Failure("“\(query)” could be \(names.sorted().prefix(4).joined(separator: ", ")). Give the full name or the UDID.")
    }

    /// Boots the simulator if it isn't, and waits until it has finished booting.
    /// (`bootstatus -b` can say it finished without booting, so it boots first.)
    static func boot(_ udid: String) async throws {
        do {
            _ = try await simctl(["boot", udid])
        } catch {
            // Already booted is fine; otherwise `bootstatus` would wait forever.
            guard try await devices().first(where: { $0.udid == udid })?.isBooted == true else { throw error }
        }
        _ = try await simctl(["bootstatus", udid])
    }

    static func shutdown(_ udid: String) async throws {
        _ = try await simctl(["shutdown", udid])
    }

    /// Dark when true; nil when it can't be read.
    static func isDark(_ udid: String) async -> Bool? {
        guard let answer = try? await simctl(["ui", udid, "appearance"]) else { return nil }
        return answer == "dark" ? true : answer == "light" ? false : nil
    }

    static func setDark(_ dark: Bool, on udid: String) async throws {
        _ = try await simctl(["ui", udid, "appearance", dark ? "dark" : "light"])
    }

    /// Turns the device a quarter left (counterclockwise) or right, as Simulator's
    /// Rotate does. iOS reads it as the device being turned: apps that support the new
    /// orientation follow.
    static func rotate(_ udid: String, left: Bool) async throws {
        _ = try await xcrun(["devicectl", "device", "orientation", "rotate", "--device", udid, left ? "left" : "right"], tool: "devicectl")
    }

    /// A PNG of the screen.
    static func screenshot(_ udid: String) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "nems-simulator-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try await simctl(["io", udid, "screenshot", "--type=png", file.path])
        return try Data(contentsOf: file)
    }

    // MARK: - Running simctl

    private static func simctl(_ arguments: [String]) async throws -> String {
        try await xcrun(["simctl"] + arguments, tool: "simctl")
    }

    private static func xcrun(_ arguments: [String], tool: String) async throws -> String {
        guard let developer = await developerDirectory() else {
            throw Failure("Xcode isn't installed, or Command Line Tools are selected. Install Xcode, then run: sudo xcode-select -s /Applications/Xcode.app")
        }
        let result = await run("/usr/bin/xcrun", arguments, developerDirectory: developer)
        guard result.status == 0 else {
            let reason = result.output.split(separator: "\n").last.map(String.init) ?? "\(tool) failed."
            throw Failure(reason)
        }
        return result.output
    }

    private static func run(_ executable: String, _ arguments: [String], developerDirectory: String? = nil) async -> (status: Int32, output: String) {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            if let developerDirectory {
                var environment = ProcessInfo.processInfo.environment
                environment["DEVELOPER_DIR"] = developerDirectory
                process.environment = environment
            }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return (Int32(-1), error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }.value
    }
}
