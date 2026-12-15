import Foundation
import IOKit.pwr_mgt
import Security

/// The privileged helper that lets the Mac stay awake with the lid closed.
///
/// macOS sleeps when the lid closes unless an external display is attached; only
/// `pmset disablesleep 1`, which needs root, prevents that. The helper runs as a launchd
/// daemon registered through `SMAppService` (approved once by an admin) and does nothing
/// else. It always puts normal sleep back: when it starts (e.g. after a crash), when
/// the app disconnects (quit or crash), and when asked.
public enum PowerHelper {
    /// launchd label and Mach service name.
    public static let serviceName = "dev.nems.power-helper"
    /// Name of the launchd plist inside `Contents/Library/LaunchDaemons`.
    public static let plistName = "dev.nems.power-helper.plist"
    /// Bumped when the protocol changes, so the app can re-register an old helper.
    public static let version = 2
    /// Who the wakes Nems schedules belong to, so it replaces only its own.
    public static let wakeOwner = "dev.nems.scheduled-tasks"
}

/// What the app may ask the helper.
@objc(NemsPowerHelperProtocol)
public protocol PowerHelperProtocol {
    /// Turns lid-closed sleep prevention on or off. Replies whether it worked, and why not.
    func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void)
    func version(reply: @escaping @Sendable (Int) -> Void)
    /// Replaces the wakes Nems scheduled with these (seconds since 1970, comma-separated),
    /// for scheduled tasks. Since version 2.
    func scheduleWakes(_ dates: String, reply: @escaping @Sendable (Bool) -> Void)
}

/// Entry point for `Nems --power-helper`, run by launchd as root.
public enum PowerHelperMain {
    public static func run() -> Never {
        // Whatever happened before (a crash, a reboot), start with normal sleep.
        _ = HelperService.setSleepDisabled(false)
        let delegate = HelperListenerDelegate()
        let listener = NSXPCListener(machServiceName: PowerHelper.serviceName)
        // Only the Nems app signed by the same team may talk to the helper.
        if let requirement = HelperListenerDelegate.callerRequirement() {
            listener.setConnectionCodeSigningRequirement(requirement)
        }
        listener.delegate = delegate
        listener.resume()
        withExtendedLifetime((listener, delegate)) {
            dispatchMain()
        }
    }
}

final class HelperListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    /// Connections that asked for sleep to be disabled.
    private var holders: Set<ObjectIdentifier> = []

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let key = ObjectIdentifier(connection)
        let service = HelperService { [weak self] disabled in
            self?.update(key, holds: disabled)
        }
        connection.exportedInterface = NSXPCInterface(with: PowerHelperProtocol.self)
        connection.exportedObject = service
        // The app went away (quit or crash): restore normal sleep for it.
        let release: @Sendable () -> Void = { [weak self] in self?.update(key, holds: false) }
        connection.invalidationHandler = release
        connection.interruptionHandler = release
        connection.resume()
        return true
    }

    /// Sleep stays disabled while at least one connection holds it.
    private func update(_ key: ObjectIdentifier, holds: Bool) {
        lock.lock()
        let before = !holders.isEmpty
        if holds { holders.insert(key) } else { holders.remove(key) }
        let after = !holders.isEmpty
        lock.unlock()
        if before != after { _ = HelperService.setSleepDisabled(after) }
    }

    /// "Signed by the same team as this helper", so a dev build and its helper match.
    static func callerRequirement() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String else { return nil }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }
}

final class HelperService: NSObject, PowerHelperProtocol, @unchecked Sendable {
    private let onChange: (Bool) -> Void

    init(onChange: @escaping (Bool) -> Void) {
        self.onChange = onChange
    }

    func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        onChange(disabled)
        reply(true, nil)
    }

    func version(reply: @escaping @Sendable (Int) -> Void) {
        reply(PowerHelper.version)
    }

    func scheduleWakes(_ dates: String, reply: @escaping @Sendable (Bool) -> Void) {
        let wanted = dates.split(separator: ",").compactMap { Double($0) }.map { Date(timeIntervalSince1970: $0) }
            .filter { $0 > Date() }
        reply(Self.replaceWakes(with: wanted))
    }

    /// Cancels the wakes Nems set before, then sets `dates`.
    static func replaceWakes(with dates: [Date]) -> Bool {
        let owner = PowerHelper.wakeOwner as CFString
        if let events = IOPMCopyScheduledPowerEvents()?.takeRetainedValue() as? [[String: Any]] {
            for event in events where (event[kIOPMPowerEventAppNameKey] as? String) == PowerHelper.wakeOwner {
                guard let time = event[kIOPMPowerEventTimeKey] as? Date,
                      let type = event[kIOPMPowerEventTypeKey] as? String else { continue }
                IOPMCancelScheduledPowerEvent(time as CFDate, owner, type as CFString)
            }
        }
        var ok = true
        for date in dates {
            let result = IOPMSchedulePowerEvent(date as CFDate, owner, kIOPMAutoWake as CFString)
            if result != kIOReturnSuccess { ok = false }
        }
        return ok
    }

    /// Runs `pmset -a disablesleep 0|1`.
    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-a", "disablesleep", disabled ? "1" : "0"]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }
}
