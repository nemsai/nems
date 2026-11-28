import AppKit
import NemsRemote
import SwiftUI

/// The first-launch tour: pick a theme, try history suggestions, get the iPhone app and
/// pair it, and see Nems Pro. Every choice is the real setting and applies right away.
/// Help › Welcome to Nems opens it again.
struct WelcomeFlowView: View {
    enum Step: String, CaseIterable, Identifiable {
        case welcome, look, autocomplete, phone, pro
        var id: String { rawValue }

        var title: String {
            switch self {
            case .welcome: "Welcome"
            case .look: "Make It Yours"
            case .autocomplete: "Auto-complete"
            case .phone: "iPhone & iPad"
            case .pro: "Nems Pro"
            }
        }

        var symbol: String {
            switch self {
            case .welcome: "hand.wave"
            case .look: "paintpalette"
            case .autocomplete: "text.cursor"
            case .phone: "iphone"
            case .pro: "sparkles"
            }
        }
    }

    /// Set once the tour was finished or skipped; it shows at launch until then.
    static let completedKey = "welcome.completed"

    @Environment(AppModel.self) private var model
    @State private var step = Step.welcome
    @State private var visited: Set<Step> = [.welcome]

    /// Pro only in builds that offer plans.
    private var steps: [Step] {
        RemoteAccessController.shared.offersPlans ? Step.allCases : Step.allCases.filter { $0 != .pro }
    }

    var body: some View {
        HStack(spacing: 0) {
            rail
            Theme.border.frame(width: 1)
            VStack(spacing: 0) {
                Group {
                    switch step {
                    case .welcome: WelcomeIntroStep()
                    case .look: WelcomeLookStep()
                    case .autocomplete: WelcomeAutocompleteStep()
                    case .phone: WelcomePhoneStep()
                    case .pro: WelcomeProStep()
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 28)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .id(step)
                .transition(.opacity)
                footer
            }
        }
        .frame(width: 780, height: 580)
        .background(Theme.windowBackground)
        .animation(.easeOut(duration: 0.15), value: step)
        .onAppear { Analytics.track("welcome_opened") }
    }

    // MARK: Rail

    private var rail: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                MascotView(size: 34)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Nems")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text("A minute to set it up")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.bottom, 18)
            ForEach(steps) { item in
                Button { go(to: item) } label: {
                    HStack(spacing: 10) {
                        Image(systemName: visited.contains(item) && item != step ? "checkmark.circle.fill" : item.symbol)
                            .font(.system(size: 13))
                            .foregroundStyle(item == step ? Theme.accent : visited.contains(item) ? Theme.done : Theme.textSecondary)
                            .frame(width: 18)
                        Text(item.title)
                            .font(.system(size: 13, weight: item == step ? .semibold : .regular))
                            .foregroundStyle(item == step ? Theme.textPrimary : Theme.textSecondary)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(item == step ? Theme.selectedRow.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Text("Everything here is also in Settings.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(18)
        .frame(width: 210)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebarTint)
    }

    // MARK: Footer

    private var footer: some View {
        HStack {
            if step != steps.first {
                Button("Back") { move(by: -1) }
            }
            Spacer()
            if step != steps.last {
                Button("Skip Tour") { finish(skipped: true) }
                    .buttonStyle(.link)
                    .padding(.trailing, 8)
                Button(step == .welcome ? "Get Started" : "Continue") { move(by: 1) }
                    // Return runs the command in the suggestions demo.
                    .keyboardShortcut(step == .autocomplete ? nil : .defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            } else {
                Button("Start Using Nems") { finish(skipped: false) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
        }
        .controlSize(.large)
        .padding(.horizontal, 32)
        .padding(.vertical, 16)
        .overlay(alignment: .top) { Theme.hairline.frame(height: 1) }
    }

    private func move(by offset: Int) {
        guard let index = steps.firstIndex(of: step) else { return }
        let next = min(max(index + offset, 0), steps.count - 1)
        go(to: steps[next])
    }

    private func go(to target: Step) {
        step = target
        visited.insert(target)
    }

    private func finish(skipped: Bool) {
        UserDefaults.standard.set(true, forKey: Self.completedKey)
        Analytics.track(skipped ? "welcome_skipped" : "welcome_finished", [
            "step": step.rawValue,
            "theme": AppearanceStore.shared.activeTheme.name,
            "suggestions": AppPreferences.shared.suggestsFromHistory ? "on" : "off",
        ])
        model.isShowingWelcome = false
    }
}

/// A step's heading and one line under it.
struct WelcomeHeading: View {
    let title: String
    let subtitle: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 18)
    }
}

// MARK: - Look

/// Theme families, each with a light and a dark variant: picking one sets both, so the
/// look holds when macOS switches between light and dark.
private struct ThemeFamily: Identifiable {
    let name: String
    let light: String
    let dark: String
    var id: String { name }

    static let all: [ThemeFamily] = [
        ThemeFamily(name: "Nems", light: "Nems Light", dark: "Nems Dark"),
        ThemeFamily(name: "Catppuccin", light: "Catppuccin Latte", dark: "Catppuccin Mocha"),
        ThemeFamily(name: "GitHub", light: "GitHub Light Default", dark: "GitHub Dark Default"),
        ThemeFamily(name: "Tokyo Night", light: "TokyoNight Day", dark: "TokyoNight"),
        ThemeFamily(name: "Rosé Pine", light: "Rose Pine Dawn", dark: "Rose Pine"),
        ThemeFamily(name: "Gruvbox", light: "Gruvbox Light", dark: "Gruvbox Dark"),
        ThemeFamily(name: "Nord", light: "Nord Light", dark: "Nord"),
        ThemeFamily(name: "One Half", light: "One Half Light", dark: "One Half Dark"),
    ]
}

private struct WelcomeLookStep: View {
    @State private var store = AppearanceStore.shared
    private let library = ThemeLibrary.shared
    /// Four across, so the eight families fit in two rows.
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeading(title: "Make it yours", subtitle: "Pick a theme. Nems changes as you click, so look around the window.")
            Picker("Appearance", selection: $store.settings.mode) {
                ForEach(AppearanceSettings.Mode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .padding(.bottom, 16)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(ThemeFamily.all) { family in
                    if let light = library.theme(named: family.light), let dark = library.theme(named: family.dark) {
                        card(family, shown: store.isDark ? dark : light, other: store.isDark ? light : dark)
                    }
                }
            }
            Spacer(minLength: 12)
            Text("Hundreds more themes, fonts and the cursor are in Settings › Appearance.")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func isSelected(_ family: ThemeFamily) -> Bool {
        store.settings.lightTheme == family.light && store.settings.darkTheme == family.dark
    }

    private func card(_ family: ThemeFamily, shown: NemsTheme, other: NemsTheme) -> some View {
        Button {
            store.settings.lightTheme = family.light
            store.settings.darkTheme = family.dark
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                ThemeMiniPreview(theme: shown)
                    .frame(height: 62)
                HStack(spacing: 6) {
                    Text(family.name)
                        .font(.system(size: 12, weight: isSelected(family) ? .semibold : .regular))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    // The other variant, the one macOS's other appearance gets.
                    Circle().fill(Color(hex: other.background))
                        .overlay(Circle().strokeBorder(Color.primary.opacity(0.15)))
                        .frame(width: 10, height: 10)
                        .help("\(other.name) when macOS is \(store.isDark ? "light" : "dark")")
                }
            }
            .padding(7)
            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected(family) ? Theme.accent : Theme.border, lineWidth: isSelected(family) ? 2 : 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Three lines of a terminal in the theme's colors.
struct ThemeMiniPreview: View {
    let theme: NemsTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            (text("~/app", 4) + text(" % ", 2) + text("claude", nil))
            text("✓ 12 tests passed", 2)
            (text("✗ ", 1) + text("1 needs you", 3))
            HStack(spacing: 2) {
                ForEach(1..<7, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(Color(hex: theme.color(index)))
                        .frame(width: 9, height: 5)
                }
            }
            .padding(.top, 2)
        }
        .font(.system(size: 8.5, design: .monospaced))
        .lineLimit(1)
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(hex: theme.background), in: RoundedRectangle(cornerRadius: 6))
    }

    private func text(_ string: String, _ index: Int?) -> Text {
        Text(string).foregroundColor(Color(hex: index.map(theme.color) ?? theme.foreground))
    }
}

// MARK: - Auto-complete

private struct WelcomeAutocompleteStep: View {
    @State private var preferences = AppPreferences.shared
    @State private var store = AppearanceStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeading(
                title: "Commands you've typed, one key away",
                subtitle: "As you type at the prompt, Nems suggests the rest from your history, dimmed. Try it below."
            )
            SuggestionsDemo(theme: store.activeTheme, isOn: preferences.suggestsFromHistory, searchesHistory: preferences.searchesHistoryWithControlR)
                .frame(height: 170)
            HStack(spacing: 8) {
                keyHint("→", "or", "Tab", "accepts")
                keyHint("⌥→", nil, nil, "one word")
                keyHint("⌃R", nil, nil, "searches it all")
            }
            .padding(.top, 12)
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Auto-complete commands from history as you type", isOn: $preferences.suggestsFromHistory)
                Toggle("Search history with ⌃R", isOn: $preferences.searchesHistoryWithControlR)
                Toggle("Include my shell's history (~/.zsh_history and the like)", isOn: $preferences.usesShellHistory)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .padding(.top, 14)
        }
    }

    private func keyHint(_ key: String, _ joiner: String?, _ second: String?, _ label: String) -> some View {
        HStack(spacing: 4) {
            keycap(key)
            if let joiner, let second {
                Text(joiner).foregroundStyle(Theme.textSecondary)
                keycap(second)
            }
            Text(label).foregroundStyle(Theme.textSecondary)
        }
        .font(.system(size: 11))
        .padding(.trailing, 8)
    }

    private func keycap(_ key: String) -> some View {
        Text(key)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border))
            .foregroundStyle(Theme.textPrimary)
    }
}

// MARK: - iPhone & iPad

private struct WelcomePhoneStep: View {
    @State private var remote = RemoteAccessController.shared
    @Environment(\.openURL) private var openURL
    @State private var isPairing = false
    @State private var pairingProblem: String?
    @State private var devicesWhenStarted: Set<UUID> = []
    @State private var appPageQR: NSImage?

    /// Where to get the iPhone and iPad app while it isn't on the App Store.
    static var appsURL: URL? { BuildConfig.websiteURL?.appending(path: "apps") }

    private var newDevice: RemoteDevice? {
        remote.status.devices.first { !devicesWhenStarted.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeading(
                title: "Your agents, in your pocket",
                subtitle: "See which agent needs you, answer it, and get a notification when it's done, from your iPhone or iPad."
            )
            if let device = newDevice {
                paired(device)
            } else if isPairing, let invitation = remote.invitation {
                PairingCodeView(invitation: invitation)
            } else if isPairing {
                ProgressView("Making a pairing code…")
                    .controlSize(.small)
                    .padding(.top, 20)
            } else {
                HStack(alignment: .top, spacing: 16) {
                    getTheApp
                    pairCard
                }
            }
            if let pairingProblem {
                Label(pairingProblem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Theme.alertText)
                    .padding(.top, 12)
            }
        }
        .onDisappear {
            if remote.invitation != nil { remote.cancelPairing() }
        }
        // Cancel in the code view (or the code being used up) ends pairing: back to the cards.
        .onChange(of: remote.invitation?.url) { old, new in
            if old != nil, new == nil { isPairing = false }
        }
        .task {
            if let url = Self.appsURL { appPageQR = PairingCodeView.qrImage(url.absoluteString) }
        }
    }

    private var getTheApp: some View {
        card(number: 1, title: "Get the app", subtitle: "It's not on the App Store yet. Scan this with your iPhone's camera to get it.") {
            VStack(alignment: .leading, spacing: 10) {
                if let appPageQR {
                    Image(nsImage: appPageQR)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 104, height: 104)
                        .padding(6)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
                }
                Button {
                    Analytics.track("welcome_apps_page_opened")
                    Self.appsURL.map { openURL($0) }
                } label: {
                    Label("Open \(Self.appsPageName) in your browser", systemImage: "arrow.up.right.square")
                        .font(.system(size: 12))
                }
                .buttonStyle(.link)
                .disabled(Self.appsURL == nil)
            }
        }
    }

    /// "getnems.com/apps", for the link's title.
    private static var appsPageName: String {
        guard let url = appsURL, let host = url.host() else { return "the download page" }
        return (host.hasPrefix("www.") ? String(host.dropFirst(4)) : host) + url.path()
    }

    private var pairCard: some View {
        card(number: 2, title: "Pair it with this Mac", subtitle: "Free while the phone is on the same network as this Mac. Takes a QR code and a few seconds.") {
            VStack(alignment: .leading, spacing: 8) {
                Button("Show Pairing Code") { startPairing() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
                if !remote.status.devices.isEmpty {
                    Text("Paired: \(remote.status.devices.map(\.name).joined(separator: ", "))")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private func paired(_ device: RemoteDevice) -> some View {
        HStack(spacing: 14) {
            MascotView(size: 48, mood: .done)
            VStack(alignment: .leading, spacing: 4) {
                Text("Paired with \(device.name)")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Open Nems on it to see this Mac's tabs and agents. Manage devices in Settings › iPhone & iPad.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.done.opacity(0.5)))
    }

    private func startPairing() {
        devicesWhenStarted = Set(remote.status.devices.map(\.id))
        pairingProblem = nil
        if !remote.isEnabled { remote.setEnabled(true) }
        remote.startPairing()
        isPairing = true
        Analytics.track("welcome_pairing_started")
        // The background server makes the code; don't spin forever if it never answers.
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard isPairing, remote.invitation == nil, newDevice == nil else { return }
            isPairing = false
            pairingProblem = "Nems couldn't make a pairing code. Try again, or open Settings › iPhone & iPad."
        }
    }

    private func card<Content: View>(number: Int, title: String, subtitle: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("\(number)")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.accentText)
                    .frame(width: 20, height: 20)
                    .background(Theme.accentSoft, in: Circle())
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
            }
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
    }
}

// MARK: - Nems Pro

/// The Pro step's call to action: start the trial or see plans, or that Pro is active.
private struct WelcomeProBanner: View {
    @State private var account = AccountController.shared
    @Environment(\.openURL) private var openURL

    private var hasPro: Bool { account.coversThisMac }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: hasPro ? "checkmark.seal.fill" : "sparkles")
                .font(.system(size: 18))
                .foregroundStyle(hasPro ? Theme.done : Theme.accent)
                .frame(width: 36, height: 36)
                .background(hasPro ? Theme.done.opacity(0.14) : Theme.accentSoft, in: RoundedRectangle(cornerRadius: 9))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(account.coversThisMac ? "You have Nems Pro" : "Try Nems Pro")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    Text(hasPro ? "ACTIVE" : "PRO")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .foregroundStyle(hasPro ? Theme.done : Theme.accentText)
                        .background(hasPro ? Theme.done.opacity(0.14) : Theme.accentSoft, in: Capsule())
                }
                Text(account.coversThisMac
                     ? (RemoteAccessController.shared.isAnywhereOn
                        ? "Your iPhone and iPad reach this Mac from anywhere."
                        : "Your iPhone and iPad can reach this Mac from anywhere. Turn it on in Settings › iPhone & iPad.")
                     : (account.plan?.isTrialAvailable ?? true
                        ? "No card needed. The trial covers all your devices."
                        : "Subscribe on the website to reach this Mac from anywhere."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if !account.coversThisMac {
                VStack(alignment: .trailing, spacing: 4) {
                    if account.plan?.isTrialAvailable ?? true {
                        Button {
                            Analytics.track("welcome_trial_clicked")
                            account.signIn(startingTrial: true)
                        } label: {
                            if account.isSigningIn {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(account.plan?.trialDays.map { "Try Free for \($0) Days" } ?? "Try Pro Free")
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Theme.accent)
                        .disabled(account.isSigningIn)
                    }
                    Button("See Plans") {
                        Analytics.track("upgrade_clicked", ["from": "welcome"])
                        BuildConfig.plansURL.map { openURL($0) }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                    .disabled(BuildConfig.plansURL == nil)
                }
            }
        }
        .padding(14)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(hasPro ? Theme.done.opacity(0.5) : Theme.accentBorder))
        .onAppear { account.refresh() }
    }
}

/// Nems Pro on its own step: what it adds, then the way to get it.
private struct WelcomeProStep: View {
    @State private var account = AccountController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeading(
                title: account.coversThisMac ? "You're all set with Nems Pro" : "Take Nems with you",
                subtitle: "On your own network the iPhone and iPad app is free. Nems Pro lets it reach this Mac from anywhere else."
            )
            // One card, one feature per row.
            VStack(spacing: 0) {
                ForEach(Array(Self.features.enumerated()), id: \.offset) { index, item in
                    if index > 0 {
                        Theme.hairline.frame(height: 1).padding(.leading, 58)
                    }
                    feature(item.symbol, item.title, item.detail)
                }
            }
            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
            WelcomeProBanner()
                .padding(.top, 16)
        }
    }

    private static let features: [(symbol: String, title: String, detail: String)] = [
        ("antenna.radiowaves.left.and.right", "Any network", "Mobile data, the office, a café, the train."),
        ("bell.badge", "Alerts anytime", "Even with the app closed on your phone."),
        ("platter.filled.top.iphone", "Live Activity", "Your agents on the lock screen."),
        ("laptopcomputer", "Several Macs", "Every Mac on one account."),
    ]

    private func feature(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .foregroundStyle(Theme.accent)
                .frame(width: 30, height: 30)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

// MARK: - Welcome

private struct WelcomeIntroStep: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            MascotView(size: 72, mood: .done)
                .padding(.bottom, 14)
            WelcomeHeading(
                title: "Welcome to Nems",
                subtitle: "The terminal for working with coding agents. See which agent needs you, review what it changed, and answer it from your phone."
            )
            VStack(alignment: .leading, spacing: 14) {
                row("paintpalette", "Make it yours", "Pick a theme. Nems changes as you click.")
                row("text.cursor", "Auto-complete", "Commands you've typed before, one key away.")
                row("iphone", "iPhone & iPad", "Get the app and pair it with this Mac in a few seconds.")
                if RemoteAccessController.shared.offersPlans {
                    row("sparkles", "Nems Pro", "Reach this Mac from anywhere, not just your own network.")
                }
            }
            .padding(.top, 6)
        }
    }

    private func row(_ symbol: String, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .foregroundStyle(Theme.accent)
                .frame(width: 32, height: 32)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }
}
