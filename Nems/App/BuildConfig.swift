import Foundation

/// Values set at build time in Config/Base.xcconfig and the gitignored
/// Config/Secrets.xcconfig, passed through Info.plist. Each one is nil when it isn't set,
/// which turns its feature off, so a build from the public repository works without them.
nonisolated enum BuildConfig {
    /// The relay for iPhone and iPad away from this Mac's network. Never shown to users;
    /// without one there's no access from anywhere and no plan.
    static let relayURL = url("NemsRelayURL")
    /// The relay's registration key, so this Mac registers by itself.
    static let relayRegistrationKey = string("NemsRelayRegistrationKey")
    /// Where Nems Pro is sold.
    static let websiteURL = url("NemsWebsiteURL")
    /// The pricing section of the home page (there's no page of its own).
    static var plansURL: URL? {
        guard let websiteURL, var components = URLComponents(url: websiteURL, resolvingAgainstBaseURL: false) else { return nil }
        if components.path.isEmpty { components.path = "/" }
        components.fragment = "pricing"
        return components.url
    }
    static var accountURL: URL? { websiteURL?.appending(path: "dashboard") }
    /// The account's subscriptions, where a trial is kept going.
    static var subscriptionsURL: URL? { websiteURL?.appending(path: "dashboard/subscriptions") }
    /// The Aptabase server usage analytics go to, and this app's key there. Both are
    /// needed; without them nothing is sent.
    static let analyticsURL = url("NemsAnalyticsURL")
    static let analyticsAppKey = string("NemsAnalyticsAppKey")
    /// Sparkle's appcast.
    static let updateFeedURL = url("NemsUpdateFeedURL")
    /// Sparkle's EdDSA public key, which updates must be signed with.
    static let updatePublicKey = string("SUPublicEDKey")

    /// Automatic updates need both the feed and the key.
    static var isUpdatingEnabled: Bool { updateFeedURL != nil && updatePublicKey != nil }

    static func string(_ key: String) -> String? {
        guard let value = (Bundle.main.object(forInfoDictionaryKey: key) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    static func url(_ key: String) -> URL? {
        guard let value = string(key), let url = URL(string: value),
              url.scheme == "https" || url.scheme == "http", url.host() != nil else { return nil }
        return url
    }
}
