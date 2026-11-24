import SwiftUI
import ServiceManagement

/// The keep-awake modes as menu items, shared by the menu bar and the sidebar.
struct KeepAwakeModeItems: View {
    @State private var controller = KeepAwakeController.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        modeButton("Off", .off)
        modeButton("On", .on)
        Menu("For a While") {
            ForEach(1...9, id: \.self, content: hoursButton)
            Divider()
            ForEach([10, 12, 24], id: \.self, content: hoursButton)
            Divider()
            Button("Until a Date and Time…") {
                NSApp.activate()
                openWindow(id: KeepAwakeUntilView.windowID)
            }
        }
        modeButton("Until Agents Finish", .untilAgentsFinish)
        modeButton("Automatic (While Agents Work)", .automatic)
        Divider()
        Toggle("Keep the Display On", isOn: $controller.keepsDisplayOn)
        Toggle("Also With the Lid Closed", isOn: Binding(
            get: { controller.lidClosedEnabled },
            set: { $0 ? controller.enableLidClosed() : (controller.lidClosedEnabled = false) }
        ))
    }

    private func hoursButton(_ hours: Int) -> some View {
        Button(hours == 1 ? "1 Hour" : "\(hours) Hours") {
            controller.setMode(.until(Date().addingTimeInterval(TimeInterval(hours) * 3600)))
        }
    }

    private func modeButton(_ title: String, _ mode: KeepAwakeController.Mode) -> some View {
        Button {
            controller.setMode(mode)
        } label: {
            if controller.mode == mode {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

/// The sidebar row from the design: icon, "Keep awake", the current mode, and a switch.
struct KeepAwakeRow: View {
    @State private var controller = KeepAwakeController.shared
    /// The mode the switch turns back on.
    @AppStorage("keepAwake.lastMode") private var lastModeName = "automatic"

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: controller.isKeepingAwake ? "sun.max.fill" : "sun.max")
                .font(.system(size: 13))
                .foregroundStyle(controller.isKeepingAwake ? Theme.accent : Theme.textTertiary)
                .frame(width: 16)
            Menu {
                KeepAwakeModeItems()
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keep awake")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textPrimary)
                    Text(controller.summary)
                        .font(.system(size: 11))
                        .foregroundStyle(controller.lidClosedBlocker == nil ? Theme.textSecondary : Theme.alertText)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help(controller.lidClosedBlocker.map { "Lid closed: \($0)" } ?? "Choose how Nems keeps the Mac awake")
            Toggle("Keep awake", isOn: Binding(
                get: { controller.mode != .off },
                set: { on in
                    if on {
                        controller.setMode(lastModeName == "untilAgentsFinish" ? .untilAgentsFinish : lastModeName == "on" ? .on : .automatic)
                    } else {
                        lastModeName = switch controller.mode {
                        case .untilAgentsFinish: "untilAgentsFinish"
                        case .on: "on"
                        default: "automatic"
                        }
                        controller.setMode(.off)
                    }
                }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .tint(Theme.accent)
            .labelsHidden()
        }
        .padding(6)
    }
}

/// Settings › Keep awake.
struct KeepAwakeSettingsSection: View {
    @State private var controller = KeepAwakeController.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Section {
            Picker("Keep the Mac awake", selection: Binding(
                get: { ModeChoice(controller.mode) },
                set: { controller.setMode($0.mode) }
            )) {
                ForEach(ModeChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            if case .until(let date) = controller.mode {
                LabeledContent("Until") {
                    HStack {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                        Button("Change…") { openWindow(id: KeepAwakeUntilView.windowID) }
                    }
                }
            }
            Toggle("Keep the display on", isOn: $controller.keepsDisplayOn)
            Toggle("Also with the lid closed", isOn: Binding(
                get: { controller.lidClosedEnabled },
                set: { $0 ? controller.enableLidClosed() : (controller.lidClosedEnabled = false) }
            ))
            if controller.lidClosedEnabled {
                LabeledContent("Helper") {
                    switch controller.helperStatus {
                    case .enabled:
                        HStack {
                            Label("Installed", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.done)
                            Button("Remove") { controller.uninstallHelper() }
                        }
                    case .requiresApproval:
                        Button("Allow in System Settings…") { controller.installHelper() }
                    default:
                        Button("Install Helper…") { controller.installHelper() }
                    }
                }
                Toggle("Only when connected to power", isOn: $controller.lidClosedOnlyOnPower)
                Stepper(value: $controller.batteryThreshold, in: 5...80, step: 5) {
                    LabeledContent("Turn off below", value: "\(controller.batteryThreshold)% battery")
                }
                if let blocker = controller.lidClosedBlocker {
                    Text("Lid-closed mode is paused: \(blocker).")
                        .font(.callout)
                        .foregroundStyle(Theme.alertText)
                }
            }
        } header: {
            Text("Keep awake")
        } footer: {
            Text("Nems prevents idle sleep while it keeps the Mac awake, and keeps the display from turning off unless you switch that off; no admin rights needed. With the lid closed, macOS sleeps unless an external display is attached, so lid-closed mode uses a small helper that an admin approves once. It turns off on low battery, when agents finish, and when Nems quits, and normal sleep always comes back, even after a crash. Workspaces and groups can leave their agents out in their settings.")
                .foregroundStyle(.secondary)
        }
    }

    /// The modes offered in Settings (timed modes live in the menus).
    enum ModeChoice: String, CaseIterable, Identifiable {
        case off, on, untilAgentsFinish, automatic, timed

        init(_ mode: KeepAwakeController.Mode) {
            switch mode {
            case .off: self = .off
            case .on: self = .on
            case .until: self = .timed
            case .untilAgentsFinish: self = .untilAgentsFinish
            case .automatic: self = .automatic
            }
        }

        var id: String { rawValue }

        var title: String {
            switch self {
            case .off: "Off"
            case .on: "Always"
            case .untilAgentsFinish: "Until agents finish"
            case .automatic: "While agents work"
            case .timed: "Until a date and time"
            }
        }

        var mode: KeepAwakeController.Mode {
            switch self {
            case .off: .off
            case .on: .on
            case .untilAgentsFinish: .untilAgentsFinish
            case .automatic: .automatic
            case .timed: .until(Date().addingTimeInterval(3600))
            }
        }
    }
}

/// "Until a Date and Time…": picks when keep awake turns itself off.
struct KeepAwakeUntilView: View {
    static let windowID = "keep-awake-until"

    @State private var controller = KeepAwakeController.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var date = KeepAwakeUntilView.initialDate()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Keep the Mac awake until")
                .font(.headline)
            DatePicker("Date", selection: $date, in: Date()..., displayedComponents: .date)
                .datePickerStyle(.graphical)
                .labelsHidden()
            DatePicker("Time", selection: $date, in: Date()..., displayedComponents: .hourAndMinute)
            Text(durationText)
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismissWindow(id: Self.windowID) }
                    .keyboardShortcut(.cancelAction)
                Button("Keep Awake") {
                    controller.setMode(.until(date))
                    dismissWindow(id: Self.windowID)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(date <= Date())
            }
        }
        .padding(20)
        .frame(width: 300)
    }

    /// "For 5 h 20 min", or a warning once the time has passed.
    private var durationText: String {
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return "That time has passed." }
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        return "For \(formatter.string(from: seconds) ?? "")"
    }

    /// The current end time when one is set, else two hours from now on a quarter hour.
    private static func initialDate() -> Date {
        if case .until(let date) = KeepAwakeController.shared.mode, date > Date() { return date }
        let later = Date().addingTimeInterval(2 * 3600)
        let quarter: TimeInterval = 15 * 60
        return Date(timeIntervalSinceReferenceDate: (later.timeIntervalSinceReferenceDate / quarter).rounded(.up) * quarter)
    }
}
