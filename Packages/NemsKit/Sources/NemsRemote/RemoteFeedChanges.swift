import Foundation

// A pane's feed by its changes (`RemoteFeature.feedChanges`): the phone says what it has,
// compactly, and the Mac sends only what's new or different, instead of the whole feed
// (up to `AgentFeedReader.maxItems` items) every couple of seconds while an agent works.
// Items change after they appear (a command's row turns red when it fails), so it isn't
// enough to send what comes after the last one: each known item's content is compared.
// Anything that doesn't line up (another session, a cleared one) gets the whole feed.

/// What a device has of a pane's feed, oldest first: 12 bytes per item, its id's hash
/// (UInt32) then the whole item's (UInt64), little-endian. About 2 KB for a full feed.
public struct RemoteFeedKnown: Codable, Sendable, Equatable {
    public var digests: Data

    public init(digests: Data) {
        self.digests = digests
    }

    public init(_ items: some Collection<RemoteFeedItem>) {
        var data = Data(capacity: items.count * Self.entrySize)
        for item in items {
            withUnsafeBytes(of: item.idDigest.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: item.digest.littleEndian) { data.append(contentsOf: $0) }
        }
        digests = data
    }

    static let entrySize = 12

    public var count: Int { digests.count / Self.entrySize }

    func entry(_ index: Int) -> (id: UInt32, item: UInt64) {
        let start = digests.startIndex + index * Self.entrySize
        var id: UInt32 = 0
        var item: UInt64 = 0
        for offset in 0..<4 { id |= UInt32(digests[start + offset]) << (8 * offset) }
        for offset in 0..<8 { item |= UInt64(digests[start + 4 + offset]) << (8 * offset) }
        return (id, item)
    }
}

/// The feed as the Mac has it now, relative to what the device said it has: the first
/// `dropped` known items fell off the front, `updated` replace known items with the same
/// id, `appended` follow the last known one.
public struct RemoteFeedDelta: Codable, Sendable, Equatable {
    public var dropped: Int
    public var updated: [RemoteFeedItem]
    public var appended: [RemoteFeedItem]

    public init(dropped: Int, updated: [RemoteFeedItem], appended: [RemoteFeedItem]) {
        self.dropped = dropped
        self.updated = updated
        self.appended = appended
    }

    /// The changes from `known` to `fresh`, or nil when `fresh` doesn't carry on from it:
    /// then the whole feed is the answer.
    public static func make(fresh: [RemoteFeedItem], known: RemoteFeedKnown) -> RemoteFeedDelta? {
        let count = known.count
        guard count > 0, let first = fresh.first else { return nil }
        // Where the feed now starts among the known items.
        guard let start = (0..<count).first(where: { known.entry($0).id == first.idDigest }) else { return nil }
        let kept = count - start
        guard fresh.count >= kept else { return nil }
        var updated: [RemoteFeedItem] = []
        for offset in 0..<kept {
            let entry = known.entry(start + offset)
            let item = fresh[offset]
            guard item.idDigest == entry.id else { return nil }
            if item.digest != entry.item { updated.append(item) }
        }
        return RemoteFeedDelta(dropped: start, updated: updated, appended: Array(fresh[kept...]))
    }

    /// The feed now, from the items `known` was made from; nil when they don't fit (then
    /// ask for the whole feed).
    public func apply(to base: [RemoteFeedItem]) -> [RemoteFeedItem]? {
        guard dropped >= 0, dropped <= base.count else { return nil }
        var items = Array(base.dropFirst(dropped))
        for item in updated {
            guard let index = items.firstIndex(where: { $0.id == item.id }) else { return nil }
            items[index] = item
        }
        return items + appended
    }
}

extension RemoteFeedItem {
    /// Its id, hashed (FNV-1a, folded to 32 bits).
    var idDigest: UInt32 {
        let hash = Self.fnv1a(Data(id.utf8))
        return UInt32(truncatingIfNeeded: hash ^ (hash >> 32))
    }

    /// The whole item, hashed: the same on both sides for the same item.
    var digest: UInt64 {
        Self.fnv1a((try? Self.digestEncoder.encode(self)) ?? Data(id.utf8))
    }

    private static let digestEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    private static func fnv1a(_ data: Data) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash
    }
}
