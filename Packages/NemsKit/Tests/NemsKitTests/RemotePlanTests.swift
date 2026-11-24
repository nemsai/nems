import CryptoKit
import Foundation
import Testing
@testable import NemsRemote

/// Nems Pro from the website (spec 2.5): reading its answers, and the sign-in URL.
struct RemotePlanTests {
    @Test func readsTheWebsitesPlan() throws {
        let plan = try #require(NemsAccountAPI.plan([
            "state": "trial", "trial_ends_at": "2026-11-27T10:00:00Z", "ends_at": NSNull(), "trial_available": false,
        ]))
        #expect(plan.state == .trial)
        #expect(plan.trialEndsAt == ISO8601DateFormatter().date(from: "2026-11-27T10:00:00Z"))
        #expect(plan.endsAt == nil)
        #expect(!plan.isTrialAvailable)
        #expect(plan.trialDays == nil)
        #expect(NemsAccountAPI.plan(["state": "trial", "trial_available": false, "trial_days": 64])?.trialDays == 64)
        #expect(NemsAccountAPI.plan(["state": "none", "trial_available": false, "trial_days": 0])?.trialDays == nil)
        #expect(NemsAccountAPI.plan(["state": "gold"]) == nil)
        #expect(NemsAccountAPI.user(["id": 7, "name": "A", "email": "a@example.com"])?.id == 7)
    }

    /// The relay pass's expiry, as Laravel writes it with or without fractions.
    @Test func readsThePassExpiry() {
        #expect(NemsAccountAPI.date("2026-11-14T17:00:00+00:00") == ISO8601DateFormatter().date(from: "2026-11-14T17:00:00Z"))
        #expect(NemsAccountAPI.date("2026-11-14T17:00:00.000000Z") != nil)
        #expect(NemsAccountAPI.date("soon") == nil)
    }

    /// The account deletion request, as the website sends it, and nothing without one.
    @Test func readsTheDeletionRequest() throws {
        let request = try #require(NemsAccountAPI.deletionRequest(["deletion_requested_at": "2026-11-23T10:00:00+00:00", "deletion_days": 30]))
        #expect(request.requestedAt == ISO8601DateFormatter().date(from: "2026-11-23T10:00:00Z"))
        #expect(request.deadline == ISO8601DateFormatter().date(from: "2026-12-23T10:00:00Z"))
        #expect(NemsAccountAPI.deletionRequest([:]) == nil)
        #expect(NemsAccountAPI.deletionRequest(["deletion_requested_at": "2026-11-23T10:00:00+00:00"]) == nil)
    }

    @Test func readsTheDeviceLimit() throws {
        let plan = try #require(NemsAccountAPI.plan(["state": "active", "trial_available": false, "max_devices": 3, "devices_used": 3]))
        #expect(plan.maxDevices == 3)
        #expect(plan.isFull)
        let none = try #require(NemsAccountAPI.plan(["state": "none", "trial_available": true, "max_devices": NSNull(), "devices_used": 0]))
        #expect(none.maxDevices == nil)
        #expect(!none.isFull)
    }

    @Test func aTrialEndsWithoutAskingAgain() {
        let now = Date()
        let plan = NemsPlan(state: .trial, trialEndsAt: now.addingTimeInterval(9 * 86_400 - 60), isTrialAvailable: false)
        #expect(plan.isActive(at: now))
        #expect(plan.trialDaysLeft(at: now) == 9)
        let later = now.addingTimeInterval(10 * 86_400)
        #expect(plan.state(at: later) == .none)
        #expect(!plan.isActive(at: later))
    }

    @Test func signInUsesPKCE() throws {
        let api = NemsAccountAPI(baseURL: URL(string: "https://example.com")!)
        let authorization = api.authorization(client: .mac, deviceName: "Mac", intentTrial: true)
        let items = try #require(URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems)
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        #expect(authorization.url.path() == "/app/auth")
        #expect(value("redirect_uri") == "nems://auth")
        #expect(value("intent") == "trial")
        #expect(value("state") == authorization.state)
        #expect(value("code_challenge") == Data(SHA256.hash(data: Data(authorization.verifier.utf8))).base64URL)
    }

    @Test func aCallbackFromAnotherAttemptIsRefused() async {
        let api = NemsAccountAPI(baseURL: URL(string: "https://example.com")!)
        let authorization = api.authorization(client: .ios, deviceName: "iPhone")
        await #expect(throws: NemsAccountError.self) {
            _ = try await api.finish(authorization, callback: URL(string: "nems://auth?code=x&state=other")!)
        }
    }

    @Test func macsBeforeTheCountStillDecode() throws {
        let info = RemoteMacInfo(id: UUID(), name: "Mac")
        let decoded = try JSONDecoder.nemsRemote.decode(RemoteMacInfo.self, from: JSONEncoder.nemsRemote.encode(info))
        #expect(decoded.answersThisWeek == nil)
    }
}
