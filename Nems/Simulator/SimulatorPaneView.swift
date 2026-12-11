import AppKit
import SwiftUI

/// An iOS Simulator pane: a device's live screen, which the user and agents both use.
/// Mac only: never shown on a paired iPhone or iPad.
struct SimulatorPaneView: View {
    @Environment(AppModel.self) private var model
    let pane: Pane
    let tab: TerminalTab

    var body: some View {
        if let session = model.simulatorSession(forPane: pane.id) {
            VStack(spacing: 0) {
                SimulatorHeader(session: session, pane: pane, tab: tab)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.paneHeaderHeight = $0 }
                if let notice = session.notice {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.alert)
                        Text(notice).font(.system(size: 12)).lineLimit(2)
                        Spacer(minLength: 0)
                        Button("Dismiss") { session.notice = nil }.controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.chip)
                }
                ZStack {
                    // Black around the screen, like a device's bezel; the pane's own
                    // background otherwise.
                    session.phase == .running ? Color.black : Theme.paneBackground
                    SimulatorScreen(session: session)
                        .opacity(session.phase == .running ? 1 : 0)
                        .accessibilityLabel("Simulator screen")
                    if session.phase != .running {
                        SimulatorPlaceholder(session: session)
                    }
                }
            }
        }
    }
}

/// What the pane shows while there's no screen: the device, and what to do about it.
private struct SimulatorPlaceholder: View {
    let session: SimulatorSession
    private var device: SimulatorDevice? { SimulatorCatalog.shared.devices.first { $0.udid == session.udid } }

    var body: some View {
        VStack(spacing: 10) {
            switch session.phase {
            case .loading, .running:
                ProgressView().controlSize(.small)
            case .shutDown:
                DeviceOutline(family: device?.family ?? .iPhone) {
                    Image(systemName: "power")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                }
                title(session.name)
                subtitle([device?.runtime, "Shut down"].compactMap { $0 }.joined(separator: " · "))
                Button("Boot") { session.boot() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                    .padding(.top, 6)
            case .booting, .shuttingDown:
                DeviceOutline(family: device?.family ?? .iPhone) {
                    ProgressView().controlSize(.small)
                }
                title(session.name)
                subtitle(session.phase == .booting ? "Booting…" : "Shutting down…")
            case .unavailable(let reason):
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 26))
                    .foregroundStyle(Theme.textSecondary)
                    .padding(.bottom, 4)
                title("The simulator isn't available")
                subtitle(reason)
                    .textSelection(.enabled)
                Text("If Xcode is installed, the simulator service may be stuck. Quit Xcode and Simulator, then run in Terminal: killall -9 com.apple.CoreSimulator.CoreSimulatorService")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .textSelection(.enabled)
                    .padding(.top, 4)
                Button("Try Again") { session.start() }
                    .padding(.top, 6)
            }
        }
        .padding(24)
    }

    private func title(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.textPrimary)
            .padding(.top, 6)
    }

    private func subtitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Theme.textSecondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
    }
}

/// A device drawn as an outline (an iPhone with its Dynamic Island, or an iPad), with
/// something in the middle of its screen.
private struct DeviceOutline<Content: View>: View {
    let family: SimulatorDevice.Family
    @ViewBuilder let content: Content

    var body: some View {
        let isPad = family == .iPad
        let size = isPad ? CGSize(width: 78, height: 104) : CGSize(width: 54, height: 108)
        RoundedRectangle(cornerRadius: isPad ? 10 : 13, style: .continuous)
            .fill(Theme.chip)
            .strokeBorder(Theme.border, lineWidth: 1.5)
            .frame(width: size.width, height: size.height)
            .overlay(alignment: .top) {
                if !isPad {
                    Capsule()
                        .fill(Theme.border)
                        .frame(width: 16, height: 5)
                        .padding(.top, 6)
                }
            }
            .overlay { content }
    }
}

private struct SimulatorHeader: View {
    @Environment(AppModel.self) private var model
    let session: SimulatorSession
    let pane: Pane
    let tab: TerminalTab
    @State private var isHeaderHovered = false
    @State private var isHandleHovered = false
    private var isHovering: Bool { isHeaderHovered || isHandleHovered }
    private var isZoomed: Bool { tab.zoomedPaneID == pane.id }
    private var isRunning: Bool { session.phase == .running }

    var body: some View {
        HStack(spacing: 4) {
            deviceMenu
            Spacer(minLength: 4)
            HeaderIconButton(systemImage: "house", help: "Home") { session.press(.home) }
                .disabled(!isRunning)
            HeaderIconButton(systemImage: "lock", help: "Lock") { session.press(.lock) }
                .disabled(!isRunning)
            HeaderIconButton(systemImage: "rotate.left", help: "Rotate left (⌘←)") { session.rotate(left: true) }
                .disabled(!isRunning)
            HeaderIconButton(systemImage: session.isDark == true ? "sun.max" : "moon", help: session.isDark == true ? "Light appearance" : "Dark appearance") {
                session.setDark(session.isDark != true)
            }
            .disabled(!isRunning || session.isDark == nil)
            HeaderIconButton(systemImage: "camera", help: "Copy a screenshot") { session.copyScreenshot() }
                .disabled(!isRunning)
            dragHandle
            quickActions
            menu
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onMiddleClick { model.closePane(pane.id) }
        .onHover { isHeaderHovered = $0 }
        .overlay(alignment: .bottom) { Theme.hairline.frame(height: 1) }
    }

    private var deviceMenu: some View {
        Menu {
            SimulatorDeviceMenuItems(current: session.udid) { session.switchTo(SimulatorPage(udid: $0.udid, name: $0.name)) }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "iphone")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                Text(session.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose a simulator")
        .onAppear { SimulatorCatalog.shared.reload() }
    }

    private var quickActions: some View {
        HStack(spacing: 2) {
            if tab.root.panes.count > 1 || isZoomed {
                HeaderIconButton(
                    systemImage: isZoomed ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: isZoomed ? "Restore the layout (⌘⇧↩)" : "Zoom pane (⌘⇧↩)",
                    isActive: isZoomed
                ) {
                    model.toggleZoom(pane: pane.id)
                }
                .revealed(isHovering || isZoomed)
            }
            HeaderIconButton(systemImage: "xmark", help: "Close pane (⌘W). The simulator keeps running.") {
                model.closePane(pane.id)
            }
            .revealed(isHovering)
            if model.canHidePane(pane.id) {
                // Folds the pane to a rail or a header row, as terminals do.
                HeaderIconButton(systemImage: "minus", help: "Hide pane (⌘⇧H)") {
                    model.hidePane(pane.id)
                }
            }
        }
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }

    private var menu: some View {
        Menu {
            switch session.phase {
            case .shutDown: Button("Boot") { session.boot() }
            case .running, .booting: Button("Shut Down") { session.shutDown() }
            default: EmptyView()
            }
            Button("Rotate Left") { session.rotate(left: true) }
                .disabled(!isRunning)
            Button("Rotate Right") { session.rotate(left: false) }
                .disabled(!isRunning)
            Divider()
            Button("Copy Device ID") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.udid, forType: .string)
            }
            Divider()
            Button("Split Right") { model.split(.horizontal, pane: pane.id) }
            Button("Split Down") { model.split(.vertical, pane: pane.id) }
            Button("Move Pane to New Tab") { model.movePaneToNewTab(pane.id) }
                .disabled(tab.root.panes.count < 2)
            Button("Hide Pane") { model.hidePane(pane.id) }
                .disabled(!model.canHidePane(pane.id))
            Divider()
            Button("Close Pane") { model.closePane(pane.id) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Simulator pane actions")
    }

    private var dragHandle: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(Theme.chip)
            DotGrid()
                .fill(Theme.textSecondary)
                .frame(width: 13, height: 8)
            PaneDragHandle(
                paneID: pane.id,
                title: session.name,
                onBegin: { model.draggingPaneID = pane.id },
                onEnd: { model.draggingPaneID = nil },
                onHover: { isHandleHovered = $0 }
            )
        }
        .frame(width: 30, height: 20)
        .help("Drag to move or swap this pane, or onto a tab")
        .opacity(isHovering || model.draggingPaneID == pane.id ? 1 : 0)
        .animation(.easeOut(duration: 0.12), value: isHovering)
    }
}

/// The installed simulators, iPhones then iPads, for a menu.
struct SimulatorDeviceMenuItems: View {
    var current: String?
    let pick: (SimulatorDevice) -> Void
    private var catalog: SimulatorCatalog { .shared }

    var body: some View {
        if let error = catalog.error {
            Text(error)
        } else if catalog.devices.isEmpty {
            Text("Loading simulators…")
        }
        ForEach([SimulatorDevice.Family.iPhone, .iPad], id: \.self) { family in
            let devices = catalog.devices.filter { $0.family == family }
            if !devices.isEmpty {
                Section(family == .iPhone ? "iPhone" : "iPad") {
                    ForEach(devices) { device in
                        Toggle(isOn: Binding(get: { device.udid == current }, set: { _ in pick(device) })) {
                            Text(device.name + (device.isBooted ? " · Booted" : ""))
                            Text(device.runtime)
                        }
                    }
                }
            }
        }
    }
}
