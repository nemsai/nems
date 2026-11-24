import AppKit
import AuthenticationServices
import NemsRemote
import Observation
import OSLog
import Security

/// This Mac's Nems account, for the plan card in Settings › iPhone & iPad (spec 2.5).
///
/// Signing in happens on the website in a browser sheet; the token it gives back stays
/// in the Keychain. The plan is read again when the settings open, when Nems comes to
/// the front (at most every few minutes) and after signing in.
///
/// Plans cover a number of Macs: with Pro, this Mac takes a place on the plan when
/// there's room. The oldest Macs keep their places; a Mac without one works on the local
/// network only, as every Mac does for free.
@MainActor @Observable
final class AccountController: NSObject {
    static let shared = AccountController()

    private(set) var user: NemsAccountUser?
    /// Nil until the website answered once (and when signed out).
    private(set) var plan: NemsPlan?
    /// The account's Macs, oldest first, when Pro is on.
    private(set) var devices: [NemsAccountAPI.Device] = []
    /// This Mac has a place on the plan (or the website hasn't said otherwise yet).
    private(set) var isMacAllowed = true
    private(set) var isSigningIn = false
    private(set) var isChecking = false
    /// What went wrong last, in words for the card.
    private(set) var problem: String?
    /// The Keychain was read: whether there's an account is known.
    private(set) var hasLoaded = false

    var isSignedIn: Bool { user != nil }
    /// For the background server, which asks the website for this Mac's relay pass.
    var token: String? { Keychain.token }
    /// Pro, with a place for this Mac: access from anywhere can be switched on.
    var coversThisMac: Bool { isSignedIn && plan?.isActive() == true && isMacAllowed }
    /// This build can sell Pro: it knows the website.
    var isAvailable: Bool { api != nil }

    @ObservationIgnored private var session: ASWebAuthenticationSession?
    @ObservationIgnored private var lastCheck = Date.distantPast
    @ObservationIgnored private var activeObserver: NSObjectProtocol?

    private var api: NemsAccountAPI? { BuildConfig.websiteURL.map(NemsAccountAPI.init(baseURL:)) }
    private static let cacheKey = "nemsAccount"
    private static let deviceIDKey = "nemsAccountDeviceID"
    private static let recheckInterval: TimeInterval = 5 * 60
    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Nems", category: "account")

    private struct Cache: Codable {
        var user: NemsAccountUser
        var plan: NemsPlan
        var isMacAllowed: Bool?
    }

    /// This Mac, as the website counts it: an id made once and kept.
    static var thisMac: NemsAccountAPI.ThisDevice {
        let defaults = UserDefaults.standard
        let id = defaults.string(forKey: deviceIDKey).flatMap(UUID.init(uuidString:)) ?? {
            let id = UUID()
            defaults.set(id.uuidString, forKey: deviceIDKey)
            return id
        }()
        return NemsAccountAPI.ThisDevice(id: id, platform: "mac")
    }

    private static var macName: String { Host.current().localizedName ?? "Mac" }

    override private init() {
        super.init()
        // The last answer, shown right away; the Keychain is read in `start`, off the main
        // thread (a Keychain read can take a while, or wait on a permission prompt).
        if let data = UserDefaults.standard.data(forKey: Self.cacheKey),
           let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            user = cache.user
            plan = cache.plan
            isMacAllowed = cache.isMacAllowed ?? true
        }
    }

    func start() {
        guard activeObserver == nil else { return }
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AccountController.shared.refreshIfStale() }
        }
        Task {
            await Keychain.load()
            hasLoaded = true
            // Signed out elsewhere (the item was removed): drop the remembered answer.
            if Keychain.token == nil, user != nil {
                user = nil
                plan = nil
                UserDefaults.standard.removeObject(forKey: Self.cacheKey)
            }
            RemoteAccessController.shared.sendAccount()
            refresh()
        }
    }

    // MARK: - Signing in

    /// Opens the website to sign in or create an account; with `startingTrial`, it then
    /// offers the 14-day trial.
    /// For analytics: whether the sign-in in progress was to start the trial.
    private var signingInForTrial = false

    func signIn(startingTrial: Bool = false) {
        guard let api, !isSigningIn else { return }
        Analytics.track("sign_in_started", ["starting_trial": startingTrial])
        signingInForTrial = startingTrial
        let authorization = api.authorization(client: .mac, deviceName: Self.macName, intentTrial: startingTrial)
        let session = ASWebAuthenticationSession(url: authorization.url, callback: .customScheme(NemsAccountAPI.callbackScheme)) { [weak self] callback, error in
            Task { @MainActor in self?.signedIn(callback: callback, error: error, authorization: authorization, api: api) }
        }
        session.presentationContextProvider = self
        // Shares the browser's website login, so a signed-in user just continues.
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        isSigningIn = true
        problem = nil
        if !session.start() {
            isSigningIn = false
            problem = "Couldn't open the sign-in page."
        }
    }

    private func signedIn(callback: URL?, error: Error?, authorization: NemsAccountAPI.Authorization, api: NemsAccountAPI) {
        session = nil
        guard let callback else {
            isSigningIn = false
            // Closing the sheet isn't a problem worth a message.
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                problem = error?.localizedDescription
            }
            return
        }
        Task {
            defer { isSigningIn = false }
            do {
                let result = try await api.finish(authorization, callback: callback, device: Self.thisMac)
                Keychain.token = result.token
                update(user: result.user, plan: result.plan)
                Analytics.track("signed_in", ["starting_trial": signingInForTrial])
                if signingInForTrial, result.plan.state == .trial { Analytics.track("trial_started") }
                RemoteAccessController.shared.sendAccount()
                // Takes this Mac's place on the plan, if there's room.
                refresh(force: true)
            } catch {
                problem = error.localizedDescription
                Analytics.track("error_shown", ["area": "account"])
            }
        }
    }

    func signOut() {
        let token = Keychain.token
        Keychain.token = nil
        user = nil
        plan = nil
        devices = []
        isMacAllowed = true
        problem = nil
        UserDefaults.standard.removeObject(forKey: Self.cacheKey)
        RemoteAccessController.shared.sendAccount()
        if let api, let token { Task { try? await api.signOut(token: token) } }
    }

    // MARK: - The plan

    /// Reads the plan now (Settings opened, Check Again), and with Pro takes this Mac's
    /// place on the plan. `userAsked`: a failure is shown even when an earlier answer is
    /// kept. `force`: runs after a check in flight (signing in).
    func refresh(userAsked: Bool = false, force: Bool = false) {
        guard let api else {
            Self.log.error("Plan check skipped: this build has no website URL")
            return
        }
        guard let token = Keychain.token else {
            Self.log.error("Plan check skipped: no account token in the Keychain")
            if userAsked { problem = "Sign in again to see your plan." }
            return
        }
        guard !isChecking || force else { return }
        isChecking = true
        lastCheck = Date()
        Task {
            defer { isChecking = false }
            do {
                let me = try await api.me(token: token)
                isMacAllowed = try await claimPlace(me: me, api: api, token: token)
                update(user: me.user, plan: me.plan)
                devices = me.plan.isActive() ? (try? await api.devices(token: token))?.filter(\.isMac) ?? devices : []
                problem = nil
                // The server gets a relay pass now if it had none (just upgraded, a place
                // freed up); it keeps one that's still fresh.
                RemoteAccessController.shared.sendAccount()
            } catch let error as NemsAccountError where error.isSignedOut {
                signOut()
                problem = "You were signed out. Sign in again to see your plan."
            } catch {
                Self.log.error("Plan check failed: \(error.localizedDescription, privacy: .public)")
                // Offline: the last answer stands, unless someone asked.
                problem = plan == nil || userAsked ? error.localizedDescription : nil
            }
        }
    }

    /// With Pro, this Mac joins the account's Macs (when there's room) and the token is
    /// linked to it. Whether this Mac may use Pro.
    private func claimPlace(me: NemsAccountAPI.Me, api: NemsAccountAPI, token: String) async throws -> Bool {
        guard me.plan.isActive() else { return true }
        // Already linked and on the plan: nothing to claim.
        if me.isDeviceAllowed == true { return true }
        switch try await api.registerDevice(Self.thisMac, name: Self.macName, token: token) {
        case .allowed: return true
        case .full: return false
        case .proRequired: return true
        }
    }

    /// Frees the device's place on the plan; it's signed out on that iPhone or iPad.
    func remove(_ device: NemsAccountAPI.Device) {
        guard let api, let token = Keychain.token else { return }
        devices.removeAll { $0.id == device.id }
        Task {
            do {
                try await api.removeDevice(id: device.id, token: token)
            } catch {
                problem = error.localizedDescription
            }
            refresh(force: true)
        }
    }

    private func refreshIfStale() {
        guard Date().timeIntervalSince(lastCheck) > Self.recheckInterval else { return }
        refresh()
    }

    private func update(user: NemsAccountUser, plan: NemsPlan) {
        self.user = user
        self.plan = plan
        if let data = try? JSONEncoder().encode(Cache(user: user, plan: plan, isMacAllowed: isMacAllowed)) {
            UserDefaults.standard.set(data, forKey: Self.cacheKey)
        }
    }
}

extension AccountController: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow()
        }
    }
}

/// The account token, in the login Keychain; read once and kept in memory.
private enum Keychain {
    /// A test copy (NEMS_DATA_DIR) keeps its own, away from the real app's sign-in.
    private static let service = ProcessInfo.processInfo.environment["NEMS_DATA_DIR"] == nil ? "dev.nems.account" : "dev.nems.account.test"
    /// Nil until read; then the token, or nil inside for none.
    nonisolated(unsafe) private static var cached: String??

    /// Reads the token off the main thread, once.
    static func load() async {
        guard cached == nil else { return }
        let token = await Task.detached(priority: .userInitiated) { read() }.value
        if cached == nil { cached = .some(token) }
    }

    static var token: String? {
        get {
            if let cached { return cached }
            // Asked before `load` finished: read it now.
            let token = read()
            cached = .some(token)
            return token
        }
        set {
            cached = .some(newValue)
            let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
            SecItemDelete(query as CFDictionary)
            guard let newValue else { return }
            var item = query
            item[kSecValueData as String] = Data(newValue.utf8)
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    nonisolated private static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
