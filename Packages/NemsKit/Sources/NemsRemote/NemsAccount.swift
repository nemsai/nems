import CryptoKit
import Foundation

// Nems accounts and Nems Pro (spec 2.5), from the website where Pro is sold. The Mac app
// is free; using it from iPhone and iPad needs Pro: a 14-day trial with no card, or a
// subscription. Plans (Personal, Plus, Ultimate) cover a number of Macs (1, 3 or 10);
// iPhones and iPads aren't counted. Both apps sign in in a browser sheet (authorization
// code with PKCE) and then ask `GET /api/app/v1/me` for the account's plan.

/// The account's Nems Pro.
public struct NemsPlan: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable {
        /// Never subscribed, or the trial or subscription ended.
        case none
        case trial
        case active
    }

    public var state: State
    public var trialEndsAt: Date?
    /// When a paid subscription ends or renews, if known.
    public var endsAt: Date?
    /// A trial can be started now.
    public var isTrialAvailable: Bool
    /// The trial's length in days, from the website: the running trial's, or the one on
    /// offer. Nil when there's neither (or from a website before it said).
    public var trialDays: Int?
    /// How many Macs the plan covers (1, 3 or 10); nil without Pro.
    public var maxDevices: Int?
    /// Macs signed in to the account.
    public var devicesUsed: Int

    public init(state: State, trialEndsAt: Date? = nil, endsAt: Date? = nil, isTrialAvailable: Bool, trialDays: Int? = nil, maxDevices: Int? = nil, devicesUsed: Int = 0) {
        self.state = state
        self.trialEndsAt = trialEndsAt
        self.endsAt = endsAt
        self.isTrialAvailable = isTrialAvailable
        self.trialDays = trialDays
        self.maxDevices = maxDevices
        self.devicesUsed = devicesUsed
    }

    /// Every Mac the plan covers is in use: a new one can't be added.
    public var isFull: Bool { maxDevices.map { devicesUsed >= $0 } ?? false }

    /// The state now: a trial that ended since the website answered is over.
    public func state(at now: Date = Date()) -> State {
        if state == .trial, let trialEndsAt, trialEndsAt <= now { return .none }
        return state
    }

    /// iPhone and iPad work: trial or subscribed.
    public func isActive(at now: Date = Date()) -> Bool { state(at: now) != .none }

    /// Whole days left in the trial, counting today (all of them on the first day).
    public func trialDaysLeft(at now: Date = Date()) -> Int? {
        guard state(at: now) == .trial, let trialEndsAt else { return nil }
        return max(1, Int((trialEndsAt.timeIntervalSince(now) / 86_400).rounded(.up)))
    }
}

/// Who is signed in.
public struct NemsAccountUser: Codable, Sendable, Equatable {
    public var id: Int
    public var name: String
    public var email: String

    public init(id: Int, name: String, email: String) {
        self.id = id
        self.name = name
        self.email = email
    }
}

public struct NemsAccountError: LocalizedError, Sendable, Equatable {
    public var status: Int
    public var code: String
    /// With `device_limit`.
    public var maxDevices: Int?

    public init(status: Int, code: String, maxDevices: Int? = nil) {
        self.status = status
        self.code = code
        self.maxDevices = maxDevices
    }

    /// The token was revoked or expired: sign in again.
    public var isSignedOut: Bool { status == 401 }

    public var errorDescription: String? {
        switch code {
        case "invalid_grant": "Signing in didn't finish. Try again."
        case "access_denied": "Signing in was cancelled."
        case "bad_response": "The Nems website sent an answer this app can't read."
        default: status == 0 ? "Can't reach the Nems website." : "The Nems website answered \(status)."
        }
    }
}

/// The website's sign-in and account API.
public struct NemsAccountAPI: Sendable {
    public let baseURL: URL
    /// Where the browser sheet sends the code back.
    public static let callbackScheme = "nems"
    static let redirectURI = "nems://auth"

    public init(baseURL: URL) {
        self.baseURL = baseURL
    }

    /// One sign-in attempt: the page to open in the browser sheet, and what's needed to
    /// finish it when the sheet comes back.
    public struct Authorization: Sendable {
        public var url: URL
        public var state: String
        public var verifier: String
    }

    public enum Client: String, Sendable {
        case mac, ios
    }

    /// `intentTrial` offers to start the no-card trial after signing in.
    public func authorization(client: Client, deviceName: String, intentTrial: Bool = false) -> Authorization {
        let verifier = Self.randomString()
        let state = Self.randomString()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var components = URLComponents(url: baseURL.appending(path: "app/auth"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "client", value: client.rawValue),
            URLQueryItem(name: "device_name", value: String(deviceName.prefix(100))),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
        ]
        if intentTrial { items.append(URLQueryItem(name: "intent", value: "trial")) }
        components.queryItems = items
        return Authorization(url: components.url!, state: state, verifier: verifier)
    }

    public struct Session: Sendable, Equatable {
        public var token: String
        public var user: NemsAccountUser
        public var plan: NemsPlan
    }

    /// A Mac, iPhone or iPad on the account. Only the first `maxDevices` Macs (oldest
    /// first) are allowed; the others can't use Pro until one is removed or the plan
    /// grows. iPhones and iPads are allowed whenever the account has Pro.
    public struct Device: Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        /// "mac", "iphone" or "ipad".
        public var platform: String
        public var lastSeenAt: Date?
        public var isAllowed: Bool

        public var isMac: Bool { platform == "mac" }
    }

    /// The device signing in. The Mac app's platform is always "mac".
    public struct ThisDevice: Sendable {
        public var id: UUID
        /// "mac", "iphone" or "ipad".
        public var platform: String

        public init(id: UUID, platform: String) {
            self.id = id
            self.platform = platform
        }
    }

    /// The sheet came back to `callback`: swaps its code for a token.
    public func finish(_ authorization: Authorization, callback: URL, device: ThisDevice? = nil) async throws -> Session {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard value("state") == authorization.state else { throw NemsAccountError(status: 0, code: "invalid_grant") }
        if let error = value("error") { throw NemsAccountError(status: 0, code: error) }
        guard let code = value("code") else { throw NemsAccountError(status: 0, code: "invalid_grant") }
        var body = ["code": code, "code_verifier": authorization.verifier]
        if let device {
            body["device_id"] = device.id.uuidString
            body["device_platform"] = device.platform
        }
        let json = try await call("POST", "api/app/v1/token", body: body)
        guard let token = json["token"] as? String, let user = Self.user(json["user"]), let plan = Self.plan(json["plan"]) else {
            throw NemsAccountError(status: 0, code: "bad_response")
        }
        return Session(token: token, user: user, plan: plan)
    }

    public struct Me: Sendable, Equatable {
        public var user: NemsAccountUser
        public var plan: NemsPlan
        /// The device the token belongs to may use Pro (a Mac within the plan's Macs, or an
        /// iPhone or iPad with Pro). Nil when the token isn't linked to a device.
        public var isDeviceAllowed: Bool?
        /// Nil when no deletion was asked for.
        public var deletionRequest: DeletionRequest? = nil
    }

    public func me(token: String) async throws -> Me {
        let json = try await call("GET", "api/app/v1/me", token: token)
        guard let user = Self.user(json["user"]), let plan = Self.plan(json["plan"]) else {
            throw NemsAccountError(status: 0, code: "bad_response")
        }
        return Me(user: user, plan: plan, isDeviceAllowed: (json["device"] as? [String: Any])?["allowed"] as? Bool,
                  deletionRequest: Self.deletionRequest(json))
    }

    public enum Registration: Sendable, Equatable {
        case allowed
        /// Every Mac the plan covers is in use.
        case full(maxDevices: Int)
        /// No trial and no subscription.
        case proRequired
    }

    /// Before using Pro: this device joins the account's devices (a Mac only if the plan
    /// has room for it) and the token is linked to it.
    public func registerDevice(_ device: ThisDevice, name: String, token: String) async throws -> Registration {
        do {
            _ = try await call("POST", "api/app/v1/devices", body: ["device_id": device.id.uuidString, "name": name, "platform": device.platform], token: token)
            return .allowed
        } catch let error as NemsAccountError where error.code == "device_limit" {
            return .full(maxDevices: error.maxDevices ?? 0)
        } catch let error as NemsAccountError where error.code == "pro_required" {
            return .proRequired
        }
    }

    public func devices(token: String) async throws -> [Device] {
        let json = try await call("GET", "api/app/v1/devices", token: token)
        let list = json["devices"] as? [[String: Any]] ?? []
        return list.compactMap { item in
            guard let id = item["id"] as? String else { return nil }
            return Device(
                id: id,
                name: item["name"] as? String ?? "",
                platform: item["platform"] as? String ?? "mac",
                lastSeenAt: (item["last_seen_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) },
                isAllowed: item["allowed"] as? Bool ?? false
            )
        }
    }

    /// The answer to asking for a relay pass.
    public enum RelayPass: Sendable, Equatable {
        /// Valid until `expiresAt` (an hour); ask again before.
        case issued(pass: String, expiresAt: Date)
        /// No trial and no subscription.
        case proRequired
        /// Every Mac the plan covers is in use by others.
        case macNotOnPlan(maxDevices: Int)
        /// The token isn't one of this Mac's (signed in before Macs were registered).
        case notAMac
        /// The website can't issue passes right now (not set up).
        case unavailable
    }

    /// A pass for this Mac's place on the relay, `relayHostID` being the id the relay
    /// gave it. Only a Mac with a place on an active plan gets one.
    public func relayPass(relayHostID: String, token: String) async throws -> RelayPass {
        do {
            let json = try await call("POST", "api/app/v1/relay-pass", body: ["relay_host_id": relayHostID], token: token)
            guard let pass = json["pass"] as? String, !pass.isEmpty else { throw NemsAccountError(status: 200, code: "bad_response") }
            // Without a readable date: well before the hour is up.
            let expiresAt = (json["expires_at"] as? String).flatMap(Self.date) ?? Date().addingTimeInterval(45 * 60)
            return .issued(pass: pass, expiresAt: expiresAt)
        } catch let error as NemsAccountError where error.status == 403 || error.status == 503 {
            switch error.code {
            case "pro_required": return .proRequired
            case "device_limit": return .macNotOnPlan(maxDevices: error.maxDevices ?? 0)
            case "not_a_mac": return .notAMac
            default: return .unavailable
            }
        }
    }

    static func date(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    /// Frees the device's place on the plan and signs it out.
    public func removeDevice(id: String, token: String) async throws {
        _ = try await call("DELETE", "api/app/v1/devices/\(id)", token: token)
    }

    public func signOut(token: String) async throws {
        _ = try await call("DELETE", "api/app/v1/token", token: token)
    }

    /// The owner asked for the account to be deleted. An admin deletes it within `days`;
    /// until then the account works as before.
    public struct DeletionRequest: Codable, Sendable, Equatable {
        public var requestedAt: Date
        public var days: Int

        public init(requestedAt: Date, days: Int) {
            self.requestedAt = requestedAt
            self.days = days
        }

        /// The latest the account will be deleted.
        public var deadline: Date { requestedAt.addingTimeInterval(TimeInterval(days) * 86_400) }
    }

    /// Asks for the account to be deleted (App Review 5.1.1(v)). Asking again keeps the
    /// first date.
    public func requestAccountDeletion(token: String) async throws -> DeletionRequest {
        let json = try await call("POST", "api/app/v1/account/deletion-request", token: token)
        guard let request = Self.deletionRequest(json) else { throw NemsAccountError(status: 0, code: "bad_response") }
        return request
    }

    static func deletionRequest(_ json: [String: Any]) -> DeletionRequest? {
        guard let raw = json["deletion_requested_at"] as? String, let date = date(raw),
              let days = json["deletion_days"] as? Int else { return nil }
        return DeletionRequest(requestedAt: date, days: days)
    }

    // MARK: - Parts

    private func call(_ method: String, _ path: String, body: [String: String]? = nil, token: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw NemsAccountError(status: 0, code: "offline")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (200..<300).contains(status) else {
            throw NemsAccountError(status: status, code: json["error"] as? String ?? "", maxDevices: json["max_devices"] as? Int)
        }
        return json
    }

    static func user(_ value: Any?) -> NemsAccountUser? {
        guard let json = value as? [String: Any], let id = json["id"] as? Int else { return nil }
        return NemsAccountUser(id: id, name: json["name"] as? String ?? "", email: json["email"] as? String ?? "")
    }

    /// `{"state", "trial_ends_at", "ends_at", "trial_available"}`.
    static func plan(_ value: Any?) -> NemsPlan? {
        guard let json = value as? [String: Any], let raw = json["state"] as? String, let state = NemsPlan.State(rawValue: raw) else { return nil }
        func date(_ key: String) -> Date? { (json[key] as? String).flatMap { ISO8601DateFormatter().date(from: $0) } }
        return NemsPlan(
            state: state, trialEndsAt: date("trial_ends_at"), endsAt: date("ends_at"),
            isTrialAvailable: json["trial_available"] as? Bool ?? false,
            trialDays: (json["trial_days"] as? Int).flatMap { $0 > 0 ? $0 : nil },
            maxDevices: json["max_devices"] as? Int, devicesUsed: json["devices_used"] as? Int ?? 0
        )
    }

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// How long agents waited for an answer, for the plan card's "This week" (spec 2.5).
/// Counted by the background server.
public struct RemoteWeekStats: Codable, Sendable, Equatable {
    /// Seconds agents spent waiting for you, per day, oldest first; the last is today.
    public var waitedByDay: [TimeInterval]
    /// Of `waitedByDay`'s total, the part while nobody was using this Mac.
    public var waitedAway: TimeInterval
    /// The 7 days before.
    public var waitedLastWeek: TimeInterval
    /// Answers sent from paired devices, per day, like `waitedByDay`.
    public var answersByDay: [Int]

    public init(waitedByDay: [TimeInterval] = Array(repeating: 0, count: 7), waitedAway: TimeInterval = 0, waitedLastWeek: TimeInterval = 0, answersByDay: [Int] = Array(repeating: 0, count: 7)) {
        self.waitedByDay = waitedByDay
        self.waitedAway = waitedAway
        self.waitedLastWeek = waitedLastWeek
        self.answersByDay = answersByDay
    }

    public var waited: TimeInterval { waitedByDay.reduce(0, +) }
    public var answers: Int { answersByDay.reduce(0, +) }
}
