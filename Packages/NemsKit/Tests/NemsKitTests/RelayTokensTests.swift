import Foundation
import Testing
@testable import NemsRemote

@Suite(.serialized) struct RelayTokensTests {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ event: String) { lock.withLock { list.append(event) } }
        var all: [String] { lock.withLock { list } }
    }

    private static let issued = #"{"access_token":"access","access_expires_at":"2099-01-01T00:00:00Z","refresh_token":"second"}"#

    private func tokens(_ relay: RelayGateTests.FakeHTTP, _ events: Events) -> RelayTokens {
        RelayTokens(
            api: RelayAPI(baseURL: relay.url),
            refreshToken: "first",
            keepAwake: {
                events.add("awake")
                return { events.add("may sleep") }
            },
            onRotate: { events.add("saved \($0)") }
        )
    }

    @Test func staysAwakeFromTheRequestUntilTheTokenIsSaved() async throws {
        let events = Events()
        let relay = try RelayGateTests.FakeHTTP { _ in
            events.add("requested")
            return (200, Self.issued)
        }
        defer { relay.stop() }
        #expect(try await tokens(relay, events).accessToken() == "access")
        #expect(events.all == ["awake", "requested", "saved second", "may sleep"])
    }

    @Test func callersAtOnceShareOneRefresh() async throws {
        let events = Events()
        let relay = try RelayGateTests.FakeHTTP { _ in
            events.add("requested")
            usleep(200_000)
            return (200, Self.issued)
        }
        defer { relay.stop() }
        let tokens = tokens(relay, events)
        try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<10 { group.addTask { try await tokens.accessToken() } }
            for try await access in group { #expect(access == "access") }
        }
        #expect(events.all == ["awake", "requested", "saved second", "may sleep"])
    }

    /// The socket stops when the app goes to the background; its refresh mustn't.
    @Test func aCallerGivingUpDoesNotStopTheSave() async throws {
        let events = Events()
        let relay = try RelayGateTests.FakeHTTP { _ in
            events.add("requested")
            usleep(300_000)
            return (200, Self.issued)
        }
        defer { relay.stop() }
        let tokens = tokens(relay, events)
        let caller = Task { try await tokens.accessToken() }
        while !events.all.contains("requested") { try await Task.sleep(for: .milliseconds(10)) }
        caller.cancel()
        _ = try? await caller.value
        #expect(events.all == ["awake", "requested", "saved second", "may sleep"])
    }

    @Test func aFailedRefreshLetsGoAndCanBeTriedAgain() async throws {
        let events = Events()
        let relay = try RelayGateTests.FakeHTTP { _ in (503, "{}") }
        defer { relay.stop() }
        let tokens = tokens(relay, events)
        await #expect(throws: RelayAPIError.self) { try await tokens.accessToken() }
        #expect(events.all == ["awake", "may sleep"])
        relay.set { _ in (200, Self.issued) }
        #expect(try await tokens.accessToken() == "access")
        #expect(events.all == ["awake", "may sleep", "awake", "saved second", "may sleep"])
    }
}
