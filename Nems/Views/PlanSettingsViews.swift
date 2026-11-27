import SwiftUI
import NemsRemote

// Settings › iPhone & iPad: Nems Pro (spec 2.5). The Mac app, and using it from iPhone
// and iPad on the same network, are free. From anywhere needs Pro: a trial with no card
// or a subscription bought on the website. Plans cover a number of Macs; iPhones and
// iPads aren't counted. The relay behind it is never named.

/// "Your plan": not active, trial with days left, or active, for the account signed in
/// on this Mac.
struct PlanCard: View {
    @State private var account = AccountController.shared
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if account.isSignedIn, account.plan == nil {
                checking
            } else {
                switch account.plan?.state(at: .now) {
                case .trial?: trial
                case .active?: active
                default: notActive
                }
            }
            if let problem = account.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(Theme.alertText)
            }
            footer
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(account.plan?.state(at: .now) == .trial ? Theme.accentBorder : Theme.border)
        )
        .onAppear {
            account.refresh()
            Analytics.track("pro_card_viewed")
        }
    }

    // MARK: States

    private var notActive: some View {
        VStack(alignment: .leading, spacing: 12) {
            header(title: "Take Nems with you", badge: nil, subtitle: "Reach this Mac from any network with Nems Pro.", mood: .asleep)
            includes
            if account.plan?.isTrialAvailable ?? true {
                HStack(spacing: 12) {
                    Button {
                        account.signIn(startingTrial: true)
                    } label: {
                        if account.isSigningIn {
                            ProgressView().controlSize(.small).frame(width: 150)
                        } else {
                            // The length comes from the website once it answered.
                            Text(account.plan?.trialDays.map { "Try Pro free for \($0) days" } ?? "Try Pro free")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(account.isSigningIn)
                    websiteLink("See plans on \(Self.websiteName)", url: BuildConfig.plansURL)
                }
                note("No card needed. The trial starts on \(Self.websiteName) and covers all your devices.")
            } else {
                HStack(spacing: 12) {
                    Button("See Plans") {
                        Analytics.track("upgrade_clicked", ["from": "not_active"])
                        BuildConfig.plansURL.map { openURL($0) }
                    }
                        .buttonStyle(.borderedProminent)
                        .disabled(BuildConfig.plansURL == nil)
                    Button("Check Again") { account.refresh(userAsked: true) }
                        .buttonStyle(.link)
                        .disabled(account.isChecking)
                }
                note("Your free trial has ended. Paired devices keep working on this network; subscribe to reach this Mac from anywhere again.")
            }
        }
    }

    private var trial: some View {
        let ends = account.plan?.trialEndsAt ?? .now
        let left = account.plan?.trialDaysLeft(at: .now) ?? 0
        // A website that doesn't say the length: the days left are the whole bar.
        let total = max(account.plan?.trialDays ?? left, left, 1)
        return VStack(alignment: .leading, spacing: 12) {
            header(
                title: "Nems Pro", badge: "TRIAL",
                subtitle: "\(left) of \(total) days left · ends \(ends.formatted(.dateTime.day().month(.abbreviated)))\(devicesText)",
                mood: .done
            )
            ProgressView(value: Double(left), total: Double(total))
                .progressViewStyle(PlanProgressStyle())
            HStack(spacing: 12) {
                Button("Keep Pro after the trial") {
                    Analytics.track("upgrade_clicked", ["from": "trial"])
                    BuildConfig.subscriptionsURL.map { openURL($0) }
                }
                    .buttonStyle(.borderedProminent)
                    .disabled(BuildConfig.subscriptionsURL == nil)
                websiteLink("Manage on \(Self.websiteName)", url: BuildConfig.accountURL)
            }
            note("If you don't subscribe, paired devices keep working on this network. Only access from anywhere stops.")
            macWithoutPlace
            accountDevices
        }
    }

    private var active: some View {
        VStack(alignment: .leading, spacing: 12) {
            header(
                title: "Nems Pro", badge: "ACTIVE",
                subtitle: (account.plan?.endsAt.map { "Renews \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Your iPhone and iPad reach this Mac from anywhere.") + devicesText,
                mood: .done
            )
            websiteLink("Manage on \(Self.websiteName)", url: BuildConfig.accountURL)
            macWithoutPlace
            accountDevices
        }
    }

    /// Every Mac the plan covers is taken by others: this one is paused.
    @ViewBuilder private var macWithoutPlace: some View {
        if !account.isMacAllowed, let max = account.plan?.maxDevices {
            VStack(alignment: .leading, spacing: 6) {
                Label("Your plan covers \(max) \(max == 1 ? "Mac" : "Macs"), and all are in use, so this Mac works on its own network only. Remove a Mac below or choose a bigger plan on \(Self.websiteName).", systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(Theme.alertText)
                HStack(spacing: 12) {
                    websiteLink("See plans on \(Self.websiteName)", url: BuildConfig.plansURL)
                    Button("Check Again") { account.refresh(userAsked: true) }
                        .buttonStyle(.link)
                        .disabled(account.isChecking)
                }
            }
        }
    }

    /// The Macs taking the plan's places, with a way to free one.
    @ViewBuilder private var accountDevices: some View {
        if !account.devices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text("Macs on your plan")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                ForEach(account.devices) { device in
                    let isThisMac = device.id.caseInsensitiveCompare(AccountController.thisMac.id.uuidString) == .orderedSame
                    HStack(spacing: 8) {
                        Image(systemName: "laptopcomputer")
                            .foregroundStyle(.secondary)
                            .frame(width: 16)
                        Text(device.name.isEmpty ? "Mac" : device.name)
                        if isThisMac {
                            Text("This Mac")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        if !device.isAllowed {
                            Text("Not covered by your plan")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.alertText)
                        } else if !isThisMac, let seen = device.lastSeenAt {
                            Text("Last seen \(seen.formatted(.relative(presentation: .named)))")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if !isThisMac {
                            Button("Remove") { account.remove(device) }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                                .help("Frees its place on your plan and signs Nems out on that Mac.")
                        }
                    }
                    .font(.callout)
                }
            }
        }
    }

    private var checking: some View {
        HStack(spacing: 12) {
            if account.isChecking {
                ProgressView().controlSize(.small)
                Text("Checking your plan…").foregroundStyle(.secondary)
            } else {
                Text("Can't check your plan right now.").foregroundStyle(.secondary)
                Spacer()
                Button("Check Again") { account.refresh(userAsked: true) }
            }
        }
    }

    /// Who's signed in, or a way to sign in for someone who already has Pro.
    @ViewBuilder private var footer: some View {
        if let user = account.user {
            HStack(spacing: 6) {
                Text("Signed in as \(user.email.isEmpty ? user.name : user.email)")
                Text("·")
                Button("Sign Out") { account.signOut() }
                    .buttonStyle(.link)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                // Gray on the question alone: on the row, it grays the link too.
                Text("Already have Nems Pro?")
                    .foregroundStyle(.secondary)
                Button {
                    account.signIn()
                } label: {
                    Text("Sign In").underline()
                }
                .buttonStyle(.link)
                .pointerStyle(.link)
                .disabled(account.isSigningIn)
            }
            .font(.system(size: 11))
        }
    }

    /// " · 2 of 3 Macs".
    private var devicesText: String {
        guard let plan = account.plan, let max = plan.maxDevices else { return "" }
        return " · \(min(plan.devicesUsed, max)) of \(max) \(max == 1 ? "Mac" : "Macs")"
    }

    // MARK: Parts

    private func header(title: String, badge: String?, subtitle: String, mood: MascotMood) -> some View {
        HStack(alignment: .top, spacing: 12) {
            MascotView(size: 26, mood: mood)
                .frame(width: 34, height: 34)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 14, weight: .semibold))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold))
                            .tracking(0.5)
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var includes: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Nems Pro includes")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.accentText)
            ForEach(Self.features, id: \.self) { feature in
                Text("✓ \(feature)")
                    .font(.callout)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: 8))
    }

    private func websiteLink(_ title: String, url: URL?) -> some View {
        Button(title) { url.map { openURL($0) } }
            .buttonStyle(.link)
            .disabled(url == nil)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
    }

    static let features = [
        "Any network: mobile data, office, café",
        "Alerts when the app is closed",
        "Live Activity on the lock screen",
        "Several Macs on one account",
    ]

    /// "getnems.com", from the website address.
    static var websiteName: String {
        BuildConfig.websiteURL?.host().map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? "the website"
    }
}

/// The trial's days left, as a thin amber bar.
private struct PlanProgressStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.hairline)
                Capsule().fill(Theme.accent)
                    .frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
            }
        }
        .frame(height: 5)
    }
}

/// "This week": how long agents waited for you, or (with Pro) how often you answered
/// from your phone.
struct WeekCard: View {
    let stats: RemoteWeekStats
    let state: NemsPlan.State

    var body: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                if state == .none {
                    Text(Self.duration(stats.waited))
                        .font(.system(size: 20, weight: .bold))
                    Text(waitedText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if stats.waited >= 60 {
                        Text("You can answer those from your phone, free on this network.")
                            .font(.callout)
                            .foregroundStyle(Theme.accentText)
                    }
                } else {
                    Text(stats.answers == 1 ? "1 answer from your phone" : "\(stats.answers) answers from your phone")
                        .font(.system(size: 20, weight: .bold))
                    Text(comparisonText)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if state == .none {
                Bars(values: stats.waitedByDay, color: Theme.accent)
            } else {
                Bars(values: stats.answersByDay.map(Double.init), color: Theme.done, isDots: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.border))
    }

    private var waitedText: String {
        guard stats.waited >= 60 else { return "Your agents haven't waited for you this week." }
        guard stats.waitedAway >= 60 else { return "Your agents waited for you." }
        return "Your agents waited for you. \(Self.duration(stats.waitedAway)) of that was while you were away from this Mac."
    }

    private var comparisonText: String {
        let now = "Agents waited \(Self.duration(stats.waited)) in total"
        guard stats.waitedLastWeek >= 60 else { return now + "." }
        let direction = stats.waited <= stats.waitedLastWeek ? "down" : "up"
        return "\(now), \(direction) from \(Self.duration(stats.waitedLastWeek)) last week."
    }

    /// "3 h 12 min", "24 min", "0 min".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        let hours = minutes / 60
        return hours > 0 ? "\(hours) h \(minutes % 60) min" : "\(minutes) min"
    }

    /// Seven days, today last; the tallest day stands out.
    private struct Bars: View {
        let values: [Double]
        let color: Color
        var isDots = false

        var body: some View {
            let top = max(values.max() ?? 0, 1)
            HStack(alignment: .bottom, spacing: 5) {
                ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                    let isTop = value == top && value > 0
                    RoundedRectangle(cornerRadius: 2)
                        .fill(color.opacity(isTop ? 1 : 0.35))
                        .frame(width: isDots ? 10 : 9, height: isDots ? (isTop ? 9 : 5) : max(4, 44 * value / top))
                }
            }
            .frame(height: 44, alignment: .bottom)
            .accessibilityHidden(true)
        }
    }
}

/// Whether devices can reach this Mac away from its network, without naming how.
struct ReachabilityRow: View {
    let relay: RemoteRelayStatus?
    let isEnabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isReachable ? Theme.done : Theme.textTertiary.opacity(0.5))
                .frame(width: 7, height: 7)
            Text(text)
            Spacer()
            Text("End-to-end encrypted")
                .foregroundStyle(.secondary)
        }
    }

    private var isReachable: Bool { isEnabled && relay?.isConnected == true }

    private var text: String {
        if !isEnabled { return "Off" }
        if isReachable { return "Reachable from anywhere" }
        return "Same network only right now"
    }
}
