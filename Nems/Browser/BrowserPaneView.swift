import AppKit
import SwiftUI
import WebKit

/// A browser pane: address bar and the page, plus who is driving it.
struct BrowserPaneView: View {
    @Environment(AppModel.self) private var model
    let pane: Pane
    let workspace: Workspace
    let tab: TerminalTab

    /// "390 × 844 · Dark · Reduced motion — set by Claude Code".
    private func overrideSummary(_ browser: BrowserPane) -> String {
        var parts: [String] = []
        if let size = browser.viewportSize { parts.append("\(Int(size.width)) × \(Int(size.height))") }
        if let scheme = browser.colorScheme { parts.append(scheme == "dark" ? "Dark" : "Light") }
        if let motion = browser.reducedMotion { parts.append(motion == "reduce" ? "Reduced motion" : "Full motion") }
        return parts.joined(separator: " · ") + (browser.overriddenBy.map { " — set by \($0)" } ?? "")
    }

    var body: some View {
        let browser = model.browser(for: pane, in: workspace)
        VStack(spacing: 0) {
            BrowserHeader(browser: browser, pane: pane, workspace: workspace, tab: tab)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.paneHeaderHeight = $0 }
            if let pending = browser.pendingEval {
                EvalApprovalBanner(browser: browser, pending: pending)
            }
            if browser.userHasControl, let driver = browser.driver {
                TakeoverBanner(browser: browser, driver: driver)
            }
            ZStack {
                WebViewHost(webView: browser.webView)
                    .accessibilityLabel("Web page")
                if browser.url == nil, !browser.isLoading {
                    BrowserStartPage(browser: browser, workspace: workspace)
                } else if let error = browser.loadError {
                    BrowserErrorPage(error: error, browser: browser)
                }
                if let annotation = browser.annotation {
                    AnnotationLayer(annotation: annotation)
                }
            }
            .overlay(alignment: .topTrailing) {
                if let find = browser.find, browser.annotation == nil {
                    FindBar(
                        text: find.text,
                        total: find.total,
                        selected: find.index,
                        focusRequest: find.focusRequest,
                        onChange: { browser.updateFind($0) },
                        next: { browser.findNext() },
                        previous: { browser.findPrevious() },
                        close: { browser.endFind() }
                    )
                    .padding(10)
                }
            }
            .overlay(alignment: .bottom) {
                if let annotation = browser.annotation {
                    AnnotationToolbar(annotation: annotation, browser: browser, pane: pane, tab: tab)
                } else if browser.hasOverrides {
                    // An agent's `viewport` or `emulate`: say so, and offer the way back.
                    HStack(spacing: 8) {
                        Label(overrideSummary(browser), systemImage: browser.viewportSize != nil ? "rectangle.dashed" : "circle.lefthalf.filled")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                        Button("Reset") { browser.resetOverrides() }
                            .controlSize(.small)
                            .help("The pane's own size, and your Mac's appearance and motion settings")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 10)
                } else if browser.phoneSize != nil {
                    HStack(spacing: 8) {
                        Label("Sized for your phone", systemImage: "iphone")
                            .font(.system(size: 12, weight: .medium))
                        Button("Use Pane Size") { browser.declinePhoneSize() }
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.bottom, 10)
                }
            }
            .overlay {
                // The page glows while an agent drives it.
                if browser.driver != nil, !browser.userHasControl, browser.annotation == nil {
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(Theme.working.opacity(0.55), lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

private struct BrowserHeader: View {
    @Environment(AppModel.self) private var model
    let browser: BrowserPane
    let pane: Pane
    let workspace: Workspace
    let tab: TerminalTab
    @State private var address = ""
    @State private var isEditing = false
    @FocusState private var isAddressFocused: Bool
    @State private var isHeaderHovered = false
    @State private var isHandleHovered = false
    private var isHovering: Bool { isHeaderHovered || isHandleHovered }
    private var isZoomed: Bool { tab.zoomedPaneID == pane.id }

    var body: some View {
        HStack(spacing: 4) {
            HeaderIconButton(systemImage: "chevron.left", help: "Back") { browser.webView.goBack() }
                .disabled(!browser.canGoBack)
                .opacity(browser.canGoBack ? 1 : 0.4)
            HeaderIconButton(systemImage: "chevron.right", help: "Forward") { browser.webView.goForward() }
                .disabled(!browser.canGoForward)
                .opacity(browser.canGoForward ? 1 : 0.4)
            HeaderIconButton(systemImage: browser.isLoading ? "xmark" : "arrow.clockwise", help: browser.isLoading ? "Stop" : "Reload (⌘R)") {
                if browser.isLoading { browser.webView.stopLoading() } else { browser.webView.reload() }
            }
            addressField
                .padding(.horizontal, 4)
            if let driver = browser.driver {
                DriverBadge(driver: driver, userHasControl: browser.userHasControl) { browser.handBack() }
            }
            dragHandle
            quickActions
            HeaderIconButton(
                systemImage: "pencil.tip.crop.circle",
                help: browser.annotation != nil ? "Stop annotating (Esc)" : "Annotate: draw on the page, then copy it or send it to the agent",
                isActive: browser.annotation != nil
            ) {
                toggleAnnotating()
            }
            .disabled(browser.annotation == nil && !browser.canAnnotate)
            .opacity(browser.annotation != nil || browser.canAnnotate ? 1 : 0.4)
            menu
        }
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .frame(height: 34)
        .contentShape(Rectangle())
        .onMiddleClick { model.closePane(pane.id) }
        .onHover { isHeaderHovered = $0 }
        .overlay(alignment: .bottom) {
            ZStack(alignment: .leading) {
                Theme.hairline.frame(height: 1)
                if browser.isLoading {
                    GeometryReader { proxy in
                        Theme.accent.frame(width: proxy.size.width * max(0.08, browser.progress), height: 2)
                    }
                    .frame(height: 2)
                    .animation(.easeOut(duration: 0.2), value: browser.progress)
                }
            }
        }
        .onAppear { address = browser.url?.absoluteString ?? pane.browser?.url ?? "" }
        .onChange(of: browser.url) { _, url in
            if !isAddressFocused { address = url?.absoluteString ?? "" }
        }
    }

    private var addressField: some View {
        HStack(spacing: 6) {
            Image(systemName: browser.url?.scheme == "https" ? "lock.fill" : "globe")
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary)
            TextField("Search or enter address", text: $address)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isAddressFocused)
                .onSubmit {
                    browser.load(address)
                    isAddressFocused = false
                    browser.focus()
                }
                .onExitCommand {
                    address = browser.url?.absoluteString ?? ""
                    isAddressFocused = false
                }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(isAddressFocused ? Theme.accent.opacity(0.6) : .clear, lineWidth: 1)
        }
        .frame(minWidth: 80, maxWidth: .infinity)
        .help(browser.url?.absoluteString ?? "")
    }

    private var quickActions: some View {
        HStack(spacing: 2) {
            HeaderIconButton(systemImage: "rectangle.split.2x1", help: "Split right (⌘D)") {
                model.split(.horizontal, pane: pane.id)
            }
            .revealed(isHovering)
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
            HeaderIconButton(systemImage: "xmark", help: "Close pane (⌘W)") {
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
            Button("Reload") { browser.webView.reload() }
            Button("Open in Default Browser") {
                if let url = browser.url { NSWorkspace.shared.open(url) }
            }
            .disabled(browser.url == nil)
            Button(browser.annotation != nil ? "Stop Annotating" : "Annotate Page") { toggleAnnotating() }
                .disabled(browser.annotation == nil && !browser.canAnnotate)
            Button("Copy Address") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(browser.url?.absoluteString ?? "", forType: .string)
            }
            .disabled(browser.url == nil)
            Divider()
            Button("Actual Size") { browser.webView.pageZoom = 1 }
            Button("Zoom In") { browser.webView.pageZoom = min(3, browser.webView.pageZoom + 0.1) }
            Button("Zoom Out") { browser.webView.pageZoom = max(0.3, browser.webView.pageZoom - 0.1) }
            Divider()
            Button("Web Inspector Help…") { showInspectorHelp() }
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
        .accessibilityLabel("Browser pane actions")
    }

    private func toggleAnnotating() {
        if browser.annotation != nil {
            browser.stopAnnotating()
        } else {
            Task { await browser.startAnnotating() }
        }
    }

    private func showInspectorHelp() {
        let alert = NSAlert()
        alert.messageText = "Inspect this page"
        alert.informativeText = "Right-click the page and choose Inspect Element. You can also attach Safari's Web Inspector: in Safari, turn on Settings › Advanced › Show features for web developers, then choose Develop › \(Host.current().localizedName ?? "this Mac") › Nems."
        alert.runModal()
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
                title: model.browserTitle(pane.id) ?? "Browser",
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

/// "Driven by Claude Code" while an agent works the page; "Hand back" once the user took over.
private struct DriverBadge: View {
    let driver: String
    let userHasControl: Bool
    let handBack: () -> Void

    var body: some View {
        if userHasControl {
            Button(action: handBack) {
                Label("Hand back", systemImage: "arrow.uturn.backward")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.alertText)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Theme.alertSoft, in: Capsule())
            .help("Let \(driver) drive the page again")
            .fixedSize()
        } else {
            HStack(spacing: 5) {
                Circle().fill(Theme.working).frame(width: 6, height: 6)
                Text("Driven by \(driver)")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.working)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(Theme.working.opacity(0.12), in: Capsule())
            .help("\(driver) is using this page. Click into it to take over.")
            .fixedSize()
        }
    }
}

private struct TakeoverBanner: View {
    let browser: BrowserPane
    let driver: String

    /// How long the user keeps the page before the banner asks for it back: enough to finish what
    /// they took over for, short enough that a forgotten takeover doesn't leave the agent stuck.
    private static let nudgeAfter: Duration = .seconds(20)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isNudging = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(Theme.alert)
                .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 3)), isActive: isNudging && !reduceMotion)
            Text(isNudging
                 ? "\(driver) is waiting for the page. Hand it back when you're done."
                 : "You have control. \(driver)'s next browser command waits until you hand it back.")
                .font(.system(size: 12, weight: isNudging ? .medium : .regular))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(2)
                .contentTransition(.opacity)
            Spacer(minLength: 8)
            handBackButton
                .background {
                    if isNudging, !reduceMotion {
                        PulseRing(color: Theme.alert)
                    }
                }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.alertSoft)
        .overlay(alignment: .bottom) { Theme.alertBorder.frame(height: 1) }
        // the banner exists only while the user has control, so each takeover starts calm
        .task {
            try? await Task.sleep(for: Self.nudgeAfter)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.3)) { isNudging = true }
        }
    }

    @ViewBuilder private var handBackButton: some View {
        let button = Button("Hand Back") { browser.handBack() }
            .controlSize(.small)
            .help("Let \(driver) use the page again")
        if isNudging {
            button.buttonStyle(.borderedProminent).tint(Theme.alert)
        } else {
            button
        }
    }
}

/// A ring that keeps swelling out of the view behind it and fading, to draw the eye to a button.
private struct PulseRing: View {
    let color: Color

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .stroke(color, lineWidth: 2)
            .phaseAnimator([0, 1, 2]) { ring, phase in
                ring
                    .scaleEffect(phase == 0 ? 1 : 1.3)
                    .opacity(phase == 0 ? 0.8 : 0)
            } animation: { phase in
                switch phase {
                case 1: .easeOut(duration: 1.1)
                case 2: .linear(duration: 0.9) // a rest between pulses
                default: nil // back to the start at once
                }
            }
            .allowsHitTesting(false)
    }
}

private struct EvalApprovalBanner: View {
    let browser: BrowserPane
    let pending: BrowserPane.PendingEval

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "curlybraces")
                    .foregroundStyle(Theme.alert)
                Text("\(pending.agent) wants to run JavaScript in this page")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
            ScrollView {
                Text(pending.script)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.textTertiary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 90)
            .fixedSize(horizontal: false, vertical: true)
            .padding(6)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 5))
            HStack {
                Spacer()
                Button("Deny") { browser.answerEval(false) }
                    .keyboardShortcut(.cancelAction)
                Button("Always Allow in This Pane") { browser.answerEval(true, always: true) }
                Button("Allow") { browser.answerEval(true) }
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Theme.alertSoft)
        .overlay(alignment: .bottom) { Theme.alertBorder.frame(height: 1) }
    }
}

/// A new browser pane: the address bar, and the workspace's dev servers to pick from.
private struct BrowserStartPage: View {
    @Environment(AppModel.self) private var model
    let browser: BrowserPane
    let workspace: Workspace

    var body: some View {
        let servers = DevServerMonitor.shared.servers(inWorkspace: workspace.id)
        VStack(spacing: 14) {
            Image(systemName: "globe")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(Theme.textSecondary)
            Text("Type an address above, or run `nems browser open <url>` from an agent.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            if !servers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Running in this workspace")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(servers) { server in
                        Button {
                            browser.load(server.url)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "server.rack")
                                Text(server.label)
                                Text(server.process)
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            .font(.system(size: 12))
                        }
                        .buttonStyle(.link)
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paneBackground)
    }
}

private struct BrowserErrorPage: View {
    let error: String
    let browser: BrowserPane

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.alert)
            Text("The page didn't load")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(error)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
            Button("Try Again") {
                browser.loadError = nil
                browser.webView.reload()
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.paneBackground)
    }
}

/// Shows a browser pane's web view; when the pane goes off screen the view goes back to
/// the parking window, so the page keeps running.
struct WebViewHost: NSViewRepresentable {
    let webView: NemsWebView

    func makeNSView(context: Context) -> HostView { HostView() }

    func updateNSView(_ host: HostView, context: Context) {
        host.host(webView)
    }

    static func dismantleNSView(_ host: HostView, coordinator: ()) {
        host.release()
    }

    final class HostView: NSView {
        private weak var hosted: NSView?
        private var parkedObserver: NSObjectProtocol?

        deinit {
            if let parkedObserver { NotificationCenter.default.removeObserver(parkedObserver) }
        }

        func host(_ view: NSView) {
            hosted = view
            if parkedObserver == nil {
                // SwiftUI can keep two hosts for a pane while the layout changes (a split
                // collapsing when its other pane closes). When the one going away parks
                // the page, the host on screen takes it back.
                parkedObserver = NotificationCenter.default.addObserver(forName: .nemsBrowserParked, object: nil, queue: .main) { [weak self] note in
                    MainActor.assumeIsolated {
                        guard let self, (note.object as? NSView) === self.hosted else { return }
                        self.reclaimIfParked()
                    }
                }
            }
            guard view.superview !== self else { return }
            view.removeFromSuperview()
            // A host that isn't laid out yet has no size: the page keeps the size it had
            // until `layout`, instead of laying out at zero width and again at full width.
            if bounds.width > 1, bounds.height > 1 { view.frame = frame(for: view) }
            view.autoresizingMask = []
            clipsToBounds = true
            addSubview(view)
        }

        override func layout() {
            super.layout()
            if let hosted, hosted.superview === self, bounds.width > 1, bounds.height > 1 {
                let target = frame(for: hosted)
                if hosted.frame != target { hosted.frame = target }
            }
        }

        /// The whole host, or a phone's size (centred, from the top) while a phone shows
        /// the page.
        private func frame(for view: NSView) -> CGRect {
            guard let size = (view as? NemsWebView)?.forcedSize else { return bounds }
            return CGRect(x: max(0, (bounds.width - size.width) / 2), y: bounds.height - size.height, width: size.width, height: size.height)
        }

        private func reclaimIfParked() {
            guard window != nil, let hosted, hosted.superview == nil || BrowserParking.shared.isParked(hosted) else { return }
            host(hosted)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Another host may have parked the view while this one was being set up.
            reclaimIfParked()
        }

        func release() {
            guard let hosted, hosted.superview === self else { return }
            self.hosted = nil
            hosted.removeFromSuperview()
            BrowserParking.shared.park(hosted)
        }
    }
}
