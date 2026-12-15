import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import NemsRemote

/// Settings › iPhone & iPad (spec 7.1, 7.3): turn remote access on, pair a device with a
/// QR code, choose what each device may do, and see what they did.
struct RemoteSettingsView: View {
    @State private var remote = RemoteAccessController.shared
    @State private var deviceToRemove: RemoteDevice?
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            if remote.offersPlans {
                anywhereSection
            }

            Section {
                Toggle(isOn: Binding(get: { remote.isEnabled }, set: { remote.setEnabled($0) })) {
                    Text("Allow iPhone and iPad on this network")
                    Text("Works over Wi-Fi, Ethernet or your own VPN. Nems only listens while this is on.")
                }
                if remote.isEnabled, let addresses = remote.status.addresses, !addresses.isEmpty {
                    AddressRow(addresses: addresses)
                }
                // Not beside the QR code: both have six digits, and only these are typed.
                if remote.isEnabled, remote.invitation == nil, let code = remote.pairingCode {
                    TypedCodeRow(code: code)
                }
                if let problem = remote.status.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.alertText)
                        .font(.callout)
                }
            } header: {
                VStack(alignment: .leading, spacing: 14) {
                    if !remote.offersPlans {
                        introduction
                    }
                    BadgedTitle(title: "On this network", badge: "FREE", color: Theme.done)
                }
            } footer: {
                Text("Paired devices can watch your tabs and agents, read notes and code changes, and (with full access) type in any pane. Everything between this Mac and the device is end-to-end encrypted. Sessions keep running while Nems is closed.")
                    .foregroundStyle(.secondary)
            }

            pairSection

            devicesSection

            if remote.offersPlans {
                if let stats = remote.status.weekStats {
                    Section("This week") {
                        WeekCard(stats: stats, state: AccountController.shared.plan?.state(at: .now) ?? .none)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    }
                }
            }

            Section {
                if remote.log.isEmpty {
                    Text("Nothing yet.")
                        .foregroundStyle(.secondary)
                } else {
                    // The latest few; the whole log opens in a window of its own.
                    ForEach(remote.log.suffix(5).reversed()) { entry in
                        RemoteLogRow(entry: entry)
                    }
                }
            } header: {
                HStack {
                    Text("Activity")
                    Spacer()
                    if !remote.log.isEmpty {
                        Button("Open in Window") { openWindow(id: RemoteActivityWindow.id) }
                            .buttonStyle(.link)
                            .font(.callout)
                        Button("Clear") { remote.clearLog() }
                            .buttonStyle(.link)
                            .font(.callout)
                    }
                }
            } footer: {
                Text("Every connection and remote command is logged. The latest are shown here; Open in Window shows them all.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .background(OnScreenReader { remote.showPairingCode($0) })
        .onAppear {
            remote.loadLog()
        }
        .confirmationDialog(
            "Remove “\(deviceToRemove?.name ?? "")”?",
            isPresented: Binding(get: { deviceToRemove != nil }, set: { if !$0 { deviceToRemove = nil } }),
            presenting: deviceToRemove
        ) { device in
            Button("Remove", role: .destructive) { remote.remove(device) }
        } message: { _ in
            Text("It's disconnected right away and has to pair again to connect.")
        }
    }

    /// What the page is for, above its first section.
    private var introduction: some View {
        Text(remote.offersPlans
             ? "Use Nems from your iPhone and iPad. On your own network it's free. From anywhere else it needs Nems Pro."
             : "Use Nems from your iPhone and iPad.")
            .font(.callout)
            .fontWeight(.regular)
            .foregroundStyle(.secondary)
    }

    private var anywhereSection: some View {
        Section {
            if AccountController.shared.coversThisMac {
                Toggle(isOn: Binding(get: { remote.isAnywhereOn }, set: { remote.setAnywhereEnabled($0) })) {
                    Text("Allow from anywhere")
                    Text("Over any network, with alerts when the app on the device is closed.")
                }
                ReachabilityRow(relay: remote.status.relay, isEnabled: remote.isAnywhereOn)
            }
            PlanCard()
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
        } header: {
            VStack(alignment: .leading, spacing: 14) {
                introduction
                BadgedTitle(title: "From anywhere", badge: "PRO", color: Theme.accentText)
            }
        } footer: {
            Text("Devices paired on this network keep working the same way. Pro adds access from anywhere on top, with no need to pair again: sign in on both and connect once on this network.")
                .foregroundStyle(.secondary)
        }
    }

    /// The QR code works for both ways in, so it has a section of its own, after both
    /// switches.
    private var pairSection: some View {
        Section {
            if let invitation = remote.invitation, remote.canPair {
                PairingCodeView(invitation: invitation)
            } else {
                HStack {
                    Text(remote.canPair
                         ? "Scan a QR code with Nems on your iPhone or iPad."
                         : "Turn on access from anywhere or on this network first.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Show QR Code") { remote.startPairing() }
                        .disabled(!remote.canPair)
                }
            }
        } header: {
            Text("Pair a device")
        } footer: {
            if let reach = codeReach {
                Text(reach)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Where a new code works, as the server makes it: the network's addresses while
    /// that's on, the way from anywhere while it's reachable.
    private var codeReach: String? {
        let anywhere = remote.offersPlans && remote.status.relay?.isConnected == true
        switch (remote.isEnabled, anywhere) {
        case (true, true): return "The code works on this network and from anywhere."
        case (true, false): return remote.offersPlans ? "The code works on this network only." : nil
        case (false, true): return "The code works from anywhere."
        case (false, false): return nil
        }
    }

    private var devicesSection: some View {
        Section {
            if remote.status.devices.isEmpty {
                Text("No devices paired yet.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(remote.status.devices) { device in
                    RemoteDeviceRow(device: device) { deviceToRemove = device }
                }
            }
        } header: {
            Text("Paired devices")
        } footer: {
            Text("Read only: the device can watch, but can't type, run commands, change tabs or keep-awake.")
                .foregroundStyle(.secondary)
        }
    }
}

/// A section's title with FREE or PRO beside it.
private struct BadgedTitle: View {
    let title: String
    let badge: String
    let color: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            Text(badge)
                .font(.system(size: 9.5, weight: .bold))
                .tracking(0.5)
                .foregroundStyle(color)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
        }
    }
}

/// What to type on the phone: the Mac's number and name, and the others in a menu.
private struct AddressRow: View {
    /// The `.local` name first, then by how likely a phone reaches it.
    let addresses: [String]

    var body: some View {
        LabeledContent("Address") {
            HStack(spacing: 8) {
                Text(shown.joined(separator: " or "))
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                if addresses.count > shown.count {
                    Menu("Copy") {
                        ForEach(addresses, id: \.self) { address in
                            Button(address) { copy(address) }
                        }
                    } primaryAction: {
                        copy(preferred)
                    }
                    .fixedSize()
                } else {
                    Button("Copy") { copy(preferred) }
                }
            }
        }
    }

    private var preferred: String { addresses.first { !$0.contains(".local") } ?? addresses.first ?? "" }

    private var shown: [String] {
        let name = addresses.first { $0.contains(".local") }
        return [preferred] + (name.flatMap { $0 == preferred ? nil : [$0] } ?? [])
    }

    private func copy(_ address: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
    }
}

/// The six digits to type on the phone, and until when they work.
private struct TypedCodeRow: View {
    let code: RemotePairingCode
    @State private var remote = RemoteAccessController.shared

    var body: some View {
        LabeledContent("Pairing code") {
            HStack(spacing: 10) {
                if let digits = code.digits {
                    Text(digits.prefix(3) + " " + digits.suffix(3))
                        .font(.system(size: 20, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityLabel(digits.map(String.init).joined(separator: " "))
                }
                if let detail {
                    detail
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Button("New Code") { remote.newPairingCode() }
                    .disabled(code.blockedUntil != nil)
                    .fixedSize()
            }
        }
    }

    private var detail: AnyView? {
        if let until = code.blockedUntil {
            return AnyView(Text("Too many wrong codes. Codes work again at \(until.formatted(date: .omitted, time: .shortened))."))
        }
        if code.isPaused {
            return AnyView(Text("Paused after too many wrong codes."))
        }
        guard let expiresAt = code.expiresAt else { return nil }
        return AnyView(TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(expiresAt.timeIntervalSince(context.date).rounded(.up)))
            Text("changes in \(left / 60):\(String(format: "%02d", left % 60)) · works once")
        })
    }
}

/// Says whether it's really on screen: a closed or covered Settings window keeps its views,
/// so `onDisappear` alone can't tell.
private struct OnScreenReader: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Probe {
        Probe(changed: changed)
    }

    func updateNSView(_ view: Probe, context: Context) {}

    static func dismantleNSView(_ view: Probe, coordinator: ()) {
        view.changed(false)
    }

    final class Probe: NSView {
        let changed: (Bool) -> Void

        init(changed: @escaping (Bool) -> Void) {
            self.changed = changed
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(update), name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(closing), name: NSWindow.willCloseNotification, object: window)
            }
            // Not during the view update that moved it.
            DispatchQueue.main.async { [weak self] in self?.update() }
        }

        @objc private func update() {
            changed(window?.occlusionState.contains(.visible) == true)
        }

        @objc private func closing() {
            changed(false)
        }
    }
}

/// The QR code, the six digits to compare, and how long the code still works.
struct PairingCodeView: View {
    let invitation: PairingInvitation
    @State private var remote = RemoteAccessController.shared
    /// Rendered once per invitation: rebuilding it on every countdown tick made it flash.
    @State private var qrImage: NSImage?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = Int(invitation.expiresAt.timeIntervalSince(context.date))
            HStack(alignment: .top, spacing: 18) {
                Group {
                    if remaining > 0, let image = qrImage {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                    } else {
                        Image(systemName: "qrcode")
                            .font(.system(size: 60))
                            .foregroundStyle(.tertiary)
                    }
                }
                // The code is dense (an invitation is ~600 characters): big enough for a phone
                // camera at arm's length.
                .frame(width: 200, height: 200)
                .padding(8)
                .background(.white, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))

                VStack(alignment: .leading, spacing: 8) {
                    Text("Scan with Nems on your iPhone or iPad")
                        .font(.headline)
                    Text("After scanning, check that the device shows the same number:")
                        .foregroundStyle(.secondary)
                    Text(invitation.confirmationCode)
                        .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .textSelection(.enabled)
                    if remaining > 0 {
                        Text("Works once, for \(remaining / 60):\(String(format: "%02d", remaining % 60)) more.")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        Text("This code has expired.")
                            .font(.callout)
                            .foregroundStyle(Theme.alertText)
                    }
                    HStack {
                        if remaining <= 0 {
                            Button("Show New Code") { remote.startPairing() }
                        } else {
                            // For a device without a camera, or one nearby (Universal Clipboard).
                            Button("Copy Link") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(invitation.url.absoluteString, forType: .string)
                            }
                            .help("Paste it in Nems on the device: “Paste Pairing Link”")
                        }
                        Button("Cancel") { remote.cancelPairing() }
                    }
                    .padding(.top, 4)
                }
            }
            .padding(.vertical, 4)
        }
        .task(id: invitation.url) { qrImage = Self.qrImage(invitation.url.absoluteString) }
    }

    /// A crisp QR code for `text`, rasterized up front so drawing it is just a bitmap blit.
    static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: output.extent.size)
    }
}

private struct RemoteDeviceRow: View {
    let device: RemoteDevice
    let onRemove: () -> Void
    @State private var remote = RemoteAccessController.shared

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: device.kind.lowercased().contains("ipad") ? "ipad" : "iphone")
                .font(.system(size: 18))
                .foregroundStyle(device.isConnected ? Theme.done : Theme.textTertiary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                HStack(spacing: 6) {
                    if device.isConnected {
                        Circle().fill(Theme.done).frame(width: 6, height: 6)
                        Text("Connected")
                    } else if let seen = device.lastSeenAt {
                        Text("Last seen \(seen.formatted(.relative(presentation: .named)))")
                    } else {
                        Text("Paired \(device.pairedAt.formatted(date: .abbreviated, time: .omitted))")
                    }
                    Text("·")
                    Text(RemoteIdentity.fingerprint(of: device.publicKey))
                        .font(.system(size: 11, design: .monospaced))
                        .help("The device's key. The same code shows in Nems on the device.")
                }
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Access", selection: Binding(
                get: { device.access },
                set: { remote.setAccess($0, for: device) }
            )) {
                Text("Full access").tag(RemoteAccess.full)
                Text("Read only").tag(RemoteAccess.readOnly)
            }
            .labelsHidden()
            .fixedSize()
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .help("Remove this device")
        }
    }
}

/// The whole iPhone and iPad activity log, by day, newest first, with a search.
struct RemoteActivityWindow: View {
    static let id = "remote-activity"
    @State private var remote = RemoteAccessController.shared
    @State private var search = ""

    private var days: [(day: Date, entries: [RemoteLogEntry])] {
        let query = search.trimmingCharacters(in: .whitespaces)
        let entries = remote.log.reversed().filter { entry in
            query.isEmpty || entry.deviceName.localizedCaseInsensitiveContains(query) || entry.action.localizedCaseInsensitiveContains(query)
        }
        var days: [(day: Date, entries: [RemoteLogEntry])] = []
        for entry in entries {
            let day = Calendar.current.startOfDay(for: entry.at)
            if days.last?.day == day { days[days.count - 1].entries.append(entry) } else { days.append((day, [entry])) }
        }
        return days
    }

    var body: some View {
        let days = days
        Group {
            if remote.log.isEmpty {
                ContentUnavailableView("No activity yet", systemImage: "iphone", description: Text("Connections and commands from your iPhone and iPad show up here."))
            } else if days.isEmpty {
                ContentUnavailableView.search(text: search)
            } else {
                List {
                    ForEach(days, id: \.day) { day in
                        Section(day.day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
                            ForEach(day.entries) { entry in
                                RemoteLogRow(entry: entry)
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Device or action")
        .toolbar {
            ToolbarItem {
                Button("Clear", systemImage: "trash") { remote.clearLog() }
                    .disabled(remote.log.isEmpty)
                    .help("Clear the activity log")
            }
        }
        .frame(minWidth: 520, minHeight: 360)
        .onAppear { remote.loadLog() }
    }
}

private struct RemoteLogRow: View {
    let entry: RemoteLogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.at.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 54, alignment: .leading)
            Text(entry.deviceName)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Text(entry.action)
                .font(.system(size: 12))
                .foregroundStyle(entry.wasDenied ? Theme.alertText : Theme.textSecondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            if entry.wasDenied {
                Text("Refused")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.alertText)
            }
        }
        .help(entry.at.formatted(date: .abbreviated, time: .standard))
    }
}

/// The sidebar's iPhone row (spec, main window layout): whether a device is connected;
/// a click opens Settings › iPhone & iPad.
struct RemoteSidebarRow: View {
    @State private var remote = RemoteAccessController.shared
    @Environment(\.openSettings) private var openSettings
    @AppStorage("settings.tab") private var settingsTab = "general"
    @State private var isHovered = false

    var body: some View {
        Button {
            settingsTab = "remote"
            openSettings()
        } label: {
            SidebarCardRow(
                icon: icon,
                iconColor: remote.connectedDevices.isEmpty ? Theme.textTertiary : Theme.done,
                title: title
            ) {
                Text(shortDetail)
                    .foregroundStyle(remote.connectedDevices.isEmpty ? Theme.textSecondary : Theme.done)
            }
            .background(isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .onHover { isHovered = $0 }
        .buttonStyle(.plain)
        .help("iPhone and iPad access: \(detail)")
    }

    private var icon: String {
        remote.connectedDevices.first.map { $0.kind.lowercased().contains("ipad") ? "ipad" : "iphone" } ?? "iphone"
    }

    private var title: String {
        switch remote.connectedDevices.count {
        case 0: "iPhone"
        case 1: remote.connectedDevices[0].name
        case let count: "\(count) devices"
        }
    }

    private var detail: String {
        if !remote.connectedDevices.isEmpty { return "Connected" }
        let isOn = remote.isEnabled || (AccountController.shared.coversThisMac && remote.isAnywhereOn)
        if !isOn { return remote.status.devices.isEmpty ? "Not set up" : "Off" }
        return remote.status.devices.isEmpty ? "Ready to pair" : "Not connected"
    }

    /// One word for the sidebar row; the full detail is in the tooltip.
    private var shortDetail: String {
        if !remote.connectedDevices.isEmpty { return "Connected" }
        let isOn = remote.isEnabled || (AccountController.shared.coversThisMac && remote.isAnywhereOn)
        if !isOn { return remote.status.devices.isEmpty ? "Set up" : "Off" }
        return remote.status.devices.isEmpty ? "Ready" : "Away"
    }
}

