import AppKit
import IOKit.ps
import IOKit.pwr_mgt
import NemsPowerHelper
import NemsProtocol
import Observation
import ServiceManagement
import os

/// Keeps the Mac awake while agents work (spec 1.7).
///
/// Idle sleep is prevented with an `IOPMAssertion`, which needs no special rights. With
/// the lid closed macOS sleeps anyway unless an external display is attached, so the
/// optional lid-closed mode asks a small privileged helper to run `pmset disablesleep`.
/// That mode turns itself off on low battery, when agents finish, and when Nems quits;
/// the helper restores normal sleep even if Nems crashes.
@Observable
final class KeepAwakeController {
    static let shared = KeepAwakeController()

    enum Mode: Equatable, Codable {
        case off
        case on
        /// Until a moment in time.
        case until(Date)
        /// While agents are working or waiting for you; turns itself off when they finish.
        case untilAgentsFinish
        /// Whenever any agent is working or waiting for you.
        case automatic

        var label: String {
            switch self {
            case .off: "Off"
            case .on: "On"
            case .until(let date) where Calendar.current.isDateInToday(date):
                "Until \(date.formatted(date: .omitted, time: .shortened))"
            case .until(let date) where Calendar.current.isDateInTomorrow(date):
                "Until tomorrow \(date.formatted(date: .omitted, time: .shortened))"
            case .until(let date):
                "Until \(date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()))"
            case .untilAgentsFinish: "Until agents finish"
            case .automatic: "Automatic"
            }
        }
    }

    // MARK: Settings (stored in UserDefaults)

    private(set) var mode: Mode = .off
    /// Keep the screen on too, not only the system: like Amphetamine, so the display
    /// doesn't go dark and lock while agents work.
    var keepsDisplayOn: Bool {
        didSet { defaults.set(keepsDisplayOn, forKey: Keys.display); update() }
    }
    /// Also stay awake with the lid closed (needs the helper).
    var lidClosedEnabled: Bool {
        didSet { defaults.set(lidClosedEnabled, forKey: Keys.lidClosed); update() }
    }
    /// Lid-closed mode turns off below this battery level, in percent.
    var batteryThreshold: Int {
        didSet { defaults.set(batteryThreshold, forKey: Keys.battery); update() }
    }
    /// Lid-closed mode only while connected to power.
    var lidClosedOnlyOnPower: Bool {
        didSet { defaults.set(lidClosedOnlyOnPower, forKey: Keys.onlyOnPower); update() }
    }

    // MARK: State

    /// Whether Nems is keeping the Mac awake right now.
    private(set) var isKeepingAwake = false
    /// Whether sleep with the lid closed is disabled right now.
    private(set) var isLidClosedActive = false
    /// Why lid-closed mode is not active although it is enabled, if it isn't.
    private(set) var lidClosedBlocker: String?
    private(set) var helperStatus: SMAppService.Status = .notRegistered
    private(set) var batteryLevel: Int?
    private(set) var isOnPower = true

    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var assertion: IOPMAssertionID = 0
    @ObservationIgnored private var displayAssertion: IOPMAssertionID = 0
    @ObservationIgnored private var helperConnection: NSXPCConnection?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var modeStartedAt = Date()
    @ObservationIgnored private let logger = Logger(subsystem: "dev.nems", category: "keep-awake")
    /// Supplies how many participating agents are active (working or needing you).
    @ObservationIgnored var activeAgentCount: () -> Int = { 0 }

    private enum Keys {
        static let mode = "keepAwake.mode"
        static let lidClosed = "keepAwake.lidClosed"
        static let battery = "keepAwake.batteryThreshold"
        static let onlyOnPower = "keepAwake.onlyOnPower"
        static let display = "keepAwake.keepsDisplayOn"
        static let heatWarningShown = "keepAwake.heatWarningShown"
    }

    private var helperService: SMAppService { SMAppService.daemon(plistName: PowerHelper.plistName) }

    private init() {
        defaults.register(defaults: [Keys.battery: 20, Keys.lidClosed: false, Keys.onlyOnPower: false, Keys.display: true])
        keepsDisplayOn = defaults.bool(forKey: Keys.display)
        lidClosedEnabled = defaults.bool(forKey: Keys.lidClosed)
        batteryThreshold = defaults.integer(forKey: Keys.battery)
        lidClosedOnlyOnPower = defaults.bool(forKey: Keys.onlyOnPower)
        if let data = defaults.data(forKey: Keys.mode), let saved = try? JSONDecoder().decode(Mode.self, from: data) {
            mode = saved
        }
    }

    func start() {
        helperStatus = helperService.status
        refreshPower()
        // Re-evaluates every few seconds: agents, battery, and timed modes.
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            MainActor.assumeIsolated { KeepAwakeController.shared.tick() }
        }
        update()
    }

    func setMode(_ newMode: Mode) {
        if newMode != mode { Analytics.track("keep_awake_changed", ["mode": Analytics.caseName(newMode)]) }
        mode = newMode
        modeStartedAt = Date()
        if let data = try? JSONEncoder().encode(newMode) { defaults.set(data, forKey: Keys.mode) }
        update()
    }

    /// Called when Nems quits: everything goes back to normal sleep.
    func stop() {
        releaseAssertion()
        releaseDisplayAssertion()
        setLidClosed(false)
        helperConnection?.invalidate()
        helperConnection = nil
    }

    private func tick() {
        refreshPower()
        helperStatus = helperService.status
        update()
    }

    // MARK: - Decision

    private func update() {
        let active = activeAgentCount()
        switch mode {
        case .until(let date) where date <= Date():
            setMode(.off)
            return
        case .untilAgentsFinish where active == 0 && Date().timeIntervalSince(modeStartedAt) > 10:
            // The agents finished: this mode is done, and so is lid-closed mode.
            setMode(.off)
            return
        default:
            break
        }

        let shouldStayAwake: Bool = switch mode {
        case .off: false
        case .on, .until: true
        case .untilAgentsFinish: true
        case .automatic: active > 0
        }
        shouldStayAwake ? holdAssertion() : releaseAssertion()
        shouldStayAwake && keepsDisplayOn ? holdDisplayAssertion() : releaseDisplayAssertion()
        isKeepingAwake = shouldStayAwake

        // Lid-closed mode, with its safeguards.
        var blocker: String?
        if lidClosedEnabled && shouldStayAwake {
            if lidClosedOnlyOnPower && !isOnPower {
                blocker = "Only on power"
            } else if !isOnPower, let level = batteryLevel, level < batteryThreshold {
                blocker = "Battery below \(batteryThreshold)%"
            } else if helperStatus != .enabled {
                blocker = helperStatus == .requiresApproval ? "Needs approval in System Settings" : "Helper not installed"
            }
        }
        lidClosedBlocker = lidClosedEnabled && shouldStayAwake ? blocker : nil
        setLidClosed(lidClosedEnabled && shouldStayAwake && blocker == nil)
    }

    // MARK: - Idle sleep

    private func holdAssertion() {
        guard assertion == 0 else { return }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Nems is keeping the Mac awake while agents work" as CFString,
            &assertion
        )
        if result != kIOReturnSuccess {
            assertion = 0
            logger.error("Could not create the power assertion: \(result)")
        }
    }

    private func releaseAssertion() {
        guard assertion != 0 else { return }
        IOPMAssertionRelease(assertion)
        assertion = 0
    }

    private func holdDisplayAssertion() {
        guard displayAssertion == 0 else { return }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Nems is keeping the display on while agents work" as CFString,
            &displayAssertion
        )
        if result != kIOReturnSuccess {
            displayAssertion = 0
            logger.error("Could not create the display assertion: \(result)")
        }
    }

    private func releaseDisplayAssertion() {
        guard displayAssertion != 0 else { return }
        IOPMAssertionRelease(displayAssertion)
        displayAssertion = 0
    }

    // MARK: - Lid closed

    /// Registers the helper. macOS then asks an admin to allow it in System Settings.
    func installHelper() {
        do {
            try helperService.register()
        } catch {
            logger.error("Could not register the helper: \(error.localizedDescription)")
        }
        helperStatus = helperService.status
        if helperStatus == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        }
        update()
    }

    func uninstallHelper() {
        setLidClosed(false)
        try? helperService.unregister()
        helperStatus = helperService.status
        update()
    }

    /// Turns lid-closed mode on from the UI, warning once about heat.
    func enableLidClosed() {
        if !defaults.bool(forKey: Keys.heatWarningShown) {
            let alert = NSAlert()
            alert.messageText = "Keep running with the lid closed?"
            alert.informativeText = "Your Mac keeps working when you close the lid. Don't put it in a bag or a closed space while it runs: it can overheat. Nems turns this off when the battery drops below \(batteryThreshold)% and when it quits."
            alert.addButton(withTitle: "Turn On")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            defaults.set(true, forKey: Keys.heatWarningShown)
        }
        if helperService.status != .enabled { installHelper() }
        lidClosedEnabled = true
    }

    private func setLidClosed(_ active: Bool) {
        guard active != isLidClosedActive else { return }
        if active {
            helperProxy { proxy in
                proxy.setSleepDisabled(true) { ok, _ in
                    Task { @MainActor in KeepAwakeController.shared.isLidClosedActive = ok }
                }
            }
        } else {
            isLidClosedActive = false
            helperProxy { proxy in proxy.setSleepDisabled(false) { _, _ in } }
        }
    }

    /// The connection stays open while lid-closed mode is wanted: if Nems dies, the helper
    /// sees it close and restores normal sleep.
    private func helperProxy(_ body: (PowerHelperProtocol) -> Void) {
        guard helperService.status == .enabled else { return }
        if helperConnection == nil {
            let connection = NSXPCConnection(machServiceName: PowerHelper.serviceName, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: PowerHelperProtocol.self)
            connection.invalidationHandler = {
                Task { @MainActor in
                    KeepAwakeController.shared.helperConnection = nil
                    KeepAwakeController.shared.isLidClosedActive = false
                }
            }
            connection.resume()
            helperConnection = connection
        }
        let proxy = helperConnection?.remoteObjectProxyWithErrorHandler { error in
            Task { @MainActor in KeepAwakeController.shared.logger.error("Helper error: \(error.localizedDescription)") }
        } as? PowerHelperProtocol
        if let proxy { body(proxy) }
    }

    // MARK: - Power source

    private func refreshPower() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        var level: Int?
        var onPower = true
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            if let current = description[kIOPSCurrentCapacityKey] as? Int,
               let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 {
                level = current * 100 / maximum
            }
            onPower = description[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue
        }
        batteryLevel = level
        isOnPower = onPower
    }

    /// Short description for the sidebar and status bar, e.g. "Until agents finish · lid closed".
    var summary: String {
        guard mode != .off else { return "Off" }
        var text = mode.label
        if mode == .automatic { text += isKeepingAwake ? " · awake" : " · waiting for agents" }
        if isLidClosedActive { text += " · lid closed" }
        return text
    }
}
