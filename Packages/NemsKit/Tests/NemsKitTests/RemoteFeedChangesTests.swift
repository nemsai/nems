import Foundation
import Testing
@testable import NemsRemote

/// A pane's feed sent as changes from what the phone has.
struct RemoteFeedChangesTests {
    private func item(_ id: String, _ text: String? = nil) -> RemoteFeedItem {
        RemoteFeedItem(id: id, at: Date(timeIntervalSince1970: 1_000), content: .agentMessage(text ?? id))
    }

    /// The phone's side: what it has, the Mac's answer, what it ends up with.
    private func roundTrip(have: [RemoteFeedItem], now: [RemoteFeedItem]) -> (RemoteFeedDelta?, [RemoteFeedItem]?) {
        let known = RemoteFeedKnown(have)
        // Over the wire, as the protocol sends it.
        let decoded = try! JSONDecoder().decode(RemoteFeedKnown.self, from: JSONEncoder().encode(known))
        let delta = RemoteFeedDelta.make(fresh: now, known: decoded)
        return (delta, delta?.apply(to: have))
    }

    @Test func onlyNewItemsAreSent() {
        let have = ["a", "b", "c"].map { item($0) }
        let now = ["a", "b", "c", "d", "e"].map { item($0) }
        let (delta, result) = roundTrip(have: have, now: now)
        #expect(delta == RemoteFeedDelta(dropped: 0, updated: [], appended: [item("d"), item("e")]))
        #expect(result == now)
    }

    @Test func nothingNewSendsNothing() {
        let have = ["a", "b"].map { item($0) }
        let (delta, result) = roundTrip(have: have, now: have)
        #expect(delta == RemoteFeedDelta(dropped: 0, updated: [], appended: []))
        #expect(result == have)
    }

    @Test func anItemThatChangedIsSentAgain() {
        // A command's row turns red when it fails, after it first showed.
        let have = [item("a"), item("b", "running")]
        let now = [item("a"), item("b", "failed"), item("c")]
        let (delta, result) = roundTrip(have: have, now: now)
        #expect(delta == RemoteFeedDelta(dropped: 0, updated: [item("b", "failed")], appended: [item("c")]))
        #expect(result == now)
    }

    @Test func theWindowMovingOnDropsTheOldestKnown() {
        let have = ["a", "b", "c"].map { item($0) }
        let now = ["b", "c", "d"].map { item($0) }
        let (delta, result) = roundTrip(have: have, now: now)
        #expect(delta?.dropped == 1)
        #expect(result == now)
    }

    @Test func anotherConversationGetsTheWholeFeed() {
        let have = ["a", "b"].map { item($0) }
        #expect(roundTrip(have: have, now: ["x", "y"].map { item($0) }).0 == nil)
        // Moved on past everything known.
        #expect(roundTrip(have: have, now: ["c", "d"].map { item($0) }).0 == nil)
        // The same start, but not what followed it.
        #expect(roundTrip(have: ["a", "b", "c"].map { item($0) }, now: ["a", "x", "c"].map { item($0) }).0 == nil)
        // Fewer items than the known ones still there: something was taken out.
        #expect(roundTrip(have: ["a", "b", "c"].map { item($0) }, now: ["a", "b"].map { item($0) }).0 == nil)
        // Nothing known, or nothing now.
        #expect(roundTrip(have: [], now: [item("a")]).0 == nil)
        #expect(roundTrip(have: have, now: []).0 == nil)
    }

    @Test func applyingToItemsItWasntMadeForFails() {
        let delta = RemoteFeedDelta(dropped: 0, updated: [item("z")], appended: [])
        #expect(delta.apply(to: [item("a")]) == nil)
        #expect(RemoteFeedDelta(dropped: 3, updated: [], appended: []).apply(to: [item("a")]) == nil)
    }

    @Test func aFullFeedIsKnownInAFewKilobytes() {
        let have = (0..<AgentFeedReader.maxItems).map { _ in item(UUID().uuidString + "-0", String(repeating: "x", count: 2000)) }
        let bytes = try! JSONEncoder().encode(RemoteFeedKnown(have)).count
        #expect(bytes < 2_600)
    }

    @Test func theRequestAndAnswerTravelAndNeedTheFeature() throws {
        let request = RemoteRequest.feedChanges(paneID: UUID(), known: RemoteFeedKnown([item("a")]))
        #expect(try JSONDecoder().decode(RemoteRequest.self, from: JSONEncoder().encode(request)) == request)
        #expect(request.feature == .feedChanges)
        #expect(!request.needsFullAccess)
        #expect(!request.isForApp)
        #expect(RemoteFeature.offeredByThisBuild.contains(.feedChanges))
        let response = RemoteResponse.feedChanges(RemoteFeedDelta(dropped: 1, updated: [item("b")], appended: [item("c")]))
        #expect(try JSONDecoder().decode(RemoteResponse.self, from: JSONEncoder().encode(response)) == response)
    }
}
