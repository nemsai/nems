import AppKit
import Foundation
import IOSurface
import Observation

/// How the device is turned. Its screen's surface stays portrait whatever the
/// orientation: iOS draws the turned picture inside it, and touches are in its
/// coordinates, so the pane turns the picture back and maps clicks through.
enum SimulatorOrientation: Int, Sendable {
    // UIDeviceOrientation's values.
    case portrait = 1
    case portraitUpsideDown = 2
    case landscapeLeft = 3
    case landscapeRight = 4

    /// Quarter turns counterclockwise that stand the surface's picture upright.
    var quarterTurns: Int {
        switch self {
        case .portrait: 0
        case .landscapeLeft: 1
        case .portraitUpsideDown: 2
        case .landscapeRight: 3
        }
    }

    /// A point of the upright picture (fractions of its width and height) on the
    /// surface, where touches go.
    func surfacePoint(_ point: CGPoint) -> CGPoint {
        switch self {
        case .portrait: point
        case .landscapeLeft: CGPoint(x: 1 - point.y, y: point.x)
        case .portraitUpsideDown: CGPoint(x: 1 - point.x, y: 1 - point.y)
        case .landscapeRight: CGPoint(x: point.y, y: 1 - point.x)
        }
    }
}

/// What a simulator pane shows: one device's screen, and its state. Closing the pane
/// leaves the device running, so an agent's session on it carries on.
@Observable
final class SimulatorSession {
    enum Phase: Equatable {
        case loading
        /// No Xcode, the device is gone, or the bridge failed: why.
        case unavailable(String)
        case shutDown
        case booting
        case running
        case shuttingDown
    }

    let paneID: UUID
    private(set) var udid: String
    private(set) var name: String
    private(set) var phase: Phase = .loading
    /// The screen; its pixels change in place.
    private(set) var surface: IOSurface?
    private(set) var screenSize: CGSize = .zero
    private(set) var isDark: Bool?
    /// Face up and face down leave it as it was, as on a device.
    private(set) var orientation: SimulatorOrientation = .portrait
    /// The last thing that failed (a button, a screenshot), shown under the header.
    var notice: String?

    /// Called with the device's UDID and name when the user picks another one.
    @ObservationIgnored var onDeviceChange: ((UUID, SimulatorPage) -> Void)?
    @ObservationIgnored var onFocus: ((UUID) -> Void)?
    @ObservationIgnored weak var screenView: SimulatorScreenView?
    @ObservationIgnored private var bridge: NemsSimulatorBridge?
    @ObservationIgnored private var watch: Task<Void, Never>?

    init(paneID: UUID, page: SimulatorPage) {
        self.paneID = paneID
        udid = page.udid
        name = page.name
        start()
    }

    /// Connects to the device, and keeps the pane's state in step with it (it can be
    /// booted, shut down or turned from Xcode, simctl or an agent). The orientation is
    /// read more often than the rest: a turn should show at once.
    func start() {
        watch?.cancel()
        watch = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                if tick % 4 == 0 { await self?.refresh() }
                self?.readOrientation()
                tick += 1
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func readOrientation() {
        guard phase == .running, let bridge,
              let now = SimulatorOrientation(rawValue: bridge.deviceOrientation), now != orientation else { return }
        orientation = now
        screenView?.orientation = now
    }

    private func refresh() async {
        guard let developer = await SimulatorService.developerDirectory() else {
            show(.unavailable("The iOS Simulator comes with Xcode. Install Xcode from the App Store, open it once, then come back."))
            return
        }
        if bridge == nil || bridge?.udid.caseInsensitiveCompare(udid) != .orderedSame {
            do {
                bridge = try NemsSimulatorBridge(udid: udid, developerDirectory: developer)
                name = bridge?.name ?? name
            } catch {
                show(.unavailable(error.localizedDescription))
                return
            }
        }
        guard let bridge else { return }
        if phase == .booting || phase == .shuttingDown { return }
        if bridge.isBooted {
            if surface == nil { connectScreen(bridge) }
            if isDark == nil { isDark = await SimulatorService.isDark(udid) }
        } else {
            disconnectScreen()
            show(.shutDown)
        }
    }

    private func connectScreen(_ bridge: NemsSimulatorBridge) {
        screenSize = bridge.screenSize
        do {
            try bridge.startScreen { [weak self] surface in
                self?.surface = surface
                self?.screenView?.surface = surface
            }
            show(.running)
        } catch {
            // Just booted: the screen shows up a moment later; the next refresh retries.
            show(.booting)
        }
    }

    private func disconnectScreen() {
        bridge?.stopScreen()
        surface = nil
        screenView?.surface = nil
        isDark = nil
        // Read again once connected (another device, or after a reboot).
        orientation = .portrait
        screenView?.orientation = .portrait
    }

    private func show(_ phase: Phase) {
        if self.phase != phase { self.phase = phase }
    }

    // MARK: - Actions

    func boot() {
        guard phase == .shutDown else { return }
        phase = .booting
        Task {
            do {
                try await SimulatorService.boot(udid)
            } catch {
                notice = "Couldn't boot \(name): \(error)"
            }
            phase = .loading
            await refresh()
        }
    }

    func shutDown() {
        guard phase == .running || phase == .booting else { return }
        phase = .shuttingDown
        disconnectScreen()
        Task {
            do {
                try await SimulatorService.shutdown(udid)
            } catch {
                notice = "Couldn't shut down \(name): \(error)"
            }
            phase = .loading
            await refresh()
        }
    }

    /// Shows another simulator in this pane. The one shown before keeps running.
    func switchTo(_ device: SimulatorPage) {
        guard device.udid != udid else { return }
        disconnectScreen()
        bridge = nil
        udid = device.udid
        name = device.name
        phase = .loading
        notice = nil
        onDeviceChange?(paneID, device)
        start()
    }

    func press(_ button: NemsSimulatorButton) {
        guard let bridge else { return }
        do {
            try bridge.press(button, down: true)
            try bridge.press(button, down: false)
        } catch {
            notice = error.localizedDescription
        }
    }

    /// Turns the device a quarter left (counterclockwise) or right.
    func rotate(left: Bool) {
        guard phase == .running else { return }
        Task {
            do {
                try await SimulatorService.rotate(udid, left: left)
                readOrientation()
            } catch {
                notice = "Couldn't rotate \(name): \(error)"
            }
        }
    }

    func setDark(_ dark: Bool) {
        let previous = isDark
        isDark = dark
        Task {
            do {
                try await SimulatorService.setDark(dark, on: udid)
            } catch {
                isDark = previous
                notice = "Couldn't change the appearance: \(error)"
            }
        }
    }

    /// Copies a screenshot to the clipboard.
    func copyScreenshot() {
        Task {
            do {
                AppModel.putImageOnPasteboard(try await SimulatorService.screenshot(udid))
            } catch {
                notice = "Couldn't take a screenshot: \(error)"
            }
        }
    }

    // MARK: - Input from the pane

    func touch(_ phase: NemsSimulatorTouch, at ratio: CGPoint) {
        guard self.phase == .running, let bridge else { return }
        do {
            try bridge.touch(phase, at: ratio)
        } catch {
            notice = error.localizedDescription
        }
    }

    func key(_ event: NSEvent) {
        guard phase == .running, let bridge else { return }
        try? bridge.sendKeyEvent(event)
    }

    func key(usage: UInt32, down: Bool) {
        guard phase == .running, let bridge else { return }
        try? bridge.sendKeyUsage(usage, down: down)
    }

    func focus() {
        screenView?.window?.makeFirstResponder(screenView)
    }

    func close() {
        watch?.cancel()
        watch = nil
        disconnectScreen()
        bridge = nil
    }
}

/// The session of each simulator pane.
@Observable
final class SimulatorRegistry {
    static let shared = SimulatorRegistry()

    @ObservationIgnored private var sessions: [UUID: SimulatorSession] = [:]

    func existing(_ id: UUID) -> SimulatorSession? { sessions[id] }

    func session(for id: UUID, page: SimulatorPage) -> SimulatorSession {
        if let session = sessions[id] { return session }
        let session = SimulatorSession(paneID: id, page: page)
        sessions[id] = session
        return session
    }

    func close(_ id: UUID) {
        sessions.removeValue(forKey: id)?.close()
    }
}

/// The simulators installed with Xcode, for the device menus; read again when a menu
/// opens.
@Observable
final class SimulatorCatalog {
    static let shared = SimulatorCatalog()

    private(set) var devices: [SimulatorDevice] = []
    private(set) var error: String?
    @ObservationIgnored private var loading: Task<Void, Never>?

    func reload() {
        guard loading == nil else { return }
        loading = Task {
            do {
                devices = try await SimulatorService.devices()
                error = nil
            } catch {
                self.error = "\(error)"
            }
            loading = nil
        }
    }

    /// Up to date, for an agent's command.
    func current() async throws -> [SimulatorDevice] {
        let devices = try await SimulatorService.devices()
        self.devices = devices
        error = nil
        return devices
    }
}
