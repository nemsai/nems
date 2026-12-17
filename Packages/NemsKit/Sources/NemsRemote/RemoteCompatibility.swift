import Foundation

// How a phone and a Mac on different versions of Nems keep working together. People
// update the Mac app and the phone app at different times, so either side may be the
// newer one, for months.
//
// 1. The protocol version (handshake). Each side says the newest version it speaks and
//    the oldest it still understands. They talk at the newest version both speak; when
//    there's none, the Mac answers with a refusal instead of keys, and the phone tells
//    the user which side to update. Bump the version only for changes old builds can't
//    read at all; everything else goes through 2 and 3.
// 2. Features (`RemoteFeature`). The Mac lists what it can do in `RemoteMacInfo`; the
//    phone hides or explains what's missing. A request for something the Mac doesn't
//    offer, or doesn't even recognize, is answered with `.unsupported`.
// 3. Lenient decoding. A value from a newer build that this one doesn't know (a new
//    agent state, a new kind of diff line) falls back to something safe, and an item
//    that can't be read is left out of its list (`LossyArray`) instead of failing the
//    whole overview.
//
// Rules for changing the messages (the fixtures in the tests hold every release to them):
// - New fields are optional, or have a default when missing.
// - New requests, responses and events come with a `RemoteFeature`; the phone only sends
//   them to a Mac that lists it.
// - Never rename or remove a field, a case or a raw value; deprecate and keep reading it.

/// The oldest protocol version this build still understands.
public let nemsRemoteOldestProtocolVersion = 1

public enum RemoteProtocol {
    /// The version two sides talk at, or nil when they share none.
    /// - Parameters:
    ///   - theirs: the newest the other side speaks.
    ///   - theirOldest: the oldest it understands; nil from builds that only spoke one.
    public static func agreedVersion(theirs: Int, theirOldest: Int?) -> Int? {
        let shared = min(nemsRemoteProtocolVersion, theirs)
        guard shared >= max(nemsRemoteOldestProtocolVersion, theirOldest ?? theirs) else { return nil }
        return shared
    }
}

/// Two builds that share no protocol version, and which one is behind.
public struct RemoteVersionMismatch: Error, Equatable, Sendable {
    /// This side's newest.
    public var ours: Int
    /// The other side's newest and oldest.
    public var theirs: Int
    public var theirOldest: Int?

    public init(theirs: Int, theirOldest: Int?) {
        ours = nemsRemoteProtocolVersion
        self.theirs = theirs
        self.theirOldest = theirOldest
    }

    /// This build is the one to update: the other side no longer understands our newest.
    public var isOursTooOld: Bool { (theirOldest ?? theirs) > ours }
}

// MARK: - Features

/// Something a Mac can do for a phone, listed in `RemoteMacInfo.features`. Unknown names
/// from a newer Mac decode fine and are simply never asked about.
public struct RemoteFeature: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public let rawValue: String

    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    public var description: String { rawValue }

    /// Opening panes, their output, typing, Fit to screen.
    public static let terminals = RemoteFeature("terminals")
    /// `searchHistory`.
    public static let search = RemoteFeature("search")
    /// `note`, `noteAsset`.
    public static let notes = RemoteFeature("notes")
    /// `changes`, `diff`, `listFiles`, `readFile`.
    public static let code = RemoteFeature("code")
    /// `newTab`, `closeTab`.
    public static let tabs = RemoteFeature("tabs")
    /// `splitPane`, `closePane`.
    public static let panes = RemoteFeature("panes")
    /// `setKeepAwake`.
    public static let keepAwake = RemoteFeature("keepAwake")
    /// The readable feed of an agent pane, with approvals.
    public static let feed = RemoteFeature("feed")
    /// Notifications through the relay (`registerPushToken`).
    public static let pushNotifications = RemoteFeature("pushNotifications")
    /// `saveNote`: editing a tab's note.
    public static let editNotes = RemoteFeature("editNotes")
    /// `addNoteImage`: photos and pasted images in a tab's note.
    public static let noteImages = RemoteFeature("noteImages")
    /// `commit`: committing changed files.
    public static let commit = RemoteFeature("commit")
    /// `writeCommitMessage`, and `RemoteChanges.messageAgent` to say who'd write it.
    public static let commitMessage = RemoteFeature("commitMessage")
    /// `push`: pushing the branch, and `RemoteChanges.ahead` to know when.
    public static let push = RemoteFeature("push")
    /// `relayAccess`: getting back on the relay without scanning a new code.
    public static let relayAccess = RemoteFeature("relayAccess")
    /// `pasteImage`: photos from the phone for agents.
    public static let pasteImage = RemoteFeature("pasteImage")
    /// `setNotifications`: a device choosing which alerts it gets.
    public static let notificationSettings = RemoteFeature("notificationSettings")
    /// Browser panes: `RemoteTab.browsers`, `browserFrame`, `browserAction`.
    public static let browser = RemoteFeature("browser")
    /// `RemoteBrowserAction.fit` and `.unfit`.
    public static let browserFit = RemoteFeature("browserFit")
    /// `received`: the phone says how much terminal output reached it, and the Mac sends
    /// no more than a window ahead (then the screen afresh), so a slow network isn't
    /// buried under an agent's output.
    public static let terminalFlow = RemoteFeature("terminalFlow")
    /// `feedChanges`: a pane's feed as changes from what the phone has, not all of it.
    public static let feedChanges = RemoteFeature("feedChanges")
    /// `openStream` and `RemotePacket.stream`: the phone's own browser connects to sites
    /// through the Mac, so `localhost` and the Mac's network work there.
    public static let webTunnel = RemoteFeature("webTunnel")
    /// `checkCertificate`: the phone's browser trusts what the Mac trusts.
    public static let certificateTrust = RemoteFeature("certificateTrust")
    /// `browserCookies`: the phone's browser, following an agent's moves in the pane, is
    /// signed in like the pane.
    public static let browserMirror = RemoteFeature("browserMirror")
    /// `RemoteWorkspace.iconID` and `workspaceIcon`: workspaces' own icons.
    public static let workspaceIcons = RemoteFeature("workspaceIcons")
    /// `RemoteFeedItem.Content.image` and `feedImage`: pictures in the feed.
    public static let feedImages = RemoteFeature("feedImages")

    /// What every Mac could do before Macs listed their features (protocol version 1).
    public static let baseline: Set<RemoteFeature> = [.terminals, .search, .notes, .code, .tabs, .panes, .keepAwake]

    /// What a Mac built from this source offers. Add a feature here once the Mac answers
    /// its requests for real.
    public static let offeredByThisBuild: Set<RemoteFeature> = baseline.union([.editNotes, .noteImages, .commit, .commitMessage, .feed, .pasteImage, .notificationSettings, .push, .relayAccess, .browser, .browserFit, .terminalFlow, .feedChanges, .webTunnel, .browserMirror, .certificateTrust, .workspaceIcons, .feedImages])
}

extension RemoteRequest {
    /// The feature the Mac must offer to answer this; nil for connecting.
    public var feature: RemoteFeature? {
        switch self {
        case .hello, .pair, .subscribeOverview: nil
        case .openTerminal, .closeTerminal, .fitTerminal, .typeText: .terminals
        case .searchHistory: .search
        case .note, .noteAsset: .notes
        case .changes, .diff, .listFiles, .readFile: .code
        case .feed: .feed
        case .feedChanges: .feedChanges
        case .feedImage: .feedImages
        case .newTab, .closeTab: .tabs
        case .splitPane, .closePane: .panes
        case .setKeepAwake: .keepAwake
        case .saveNote: .editNotes
        case .addNoteImage: .noteImages
        case .commit: .commit
        case .writeCommitMessage: .commitMessage
        case .push: .push
        case .relayAccess: .relayAccess
        case .pasteImage: .pasteImage
        case .setNotifications: .notificationSettings
        case .registerPushToken: .pushNotifications
        case .browserFrame, .browserAction: .browser
        case .browserCookies: .browserMirror
        case .openStream: .webTunnel
        case .checkCertificate: .certificateTrust
        case .workspaceIcon: .workspaceIcons
        case .received: .terminalFlow
        }
    }
}

extension RemoteMacInfo {
    /// The Mac can answer requests for this feature (a Mac that doesn't list features
    /// can do what version 1 could).
    public func supports(_ feature: RemoteFeature) -> Bool {
        (features ?? RemoteFeature.baseline).contains(feature)
    }
}

// MARK: - Lenient decoding

/// An array that drops the elements it can't decode, instead of failing as a whole: an
/// overview with one workspace from the future still shows the others. Missing reads
/// as empty.
@propertyWrapper
public struct LossyArray<Element> {
    public var wrappedValue: [Element]

    public init(wrappedValue: [Element]) {
        self.wrappedValue = wrappedValue
    }
}

extension LossyArray: Sendable where Element: Sendable {}
extension LossyArray: Equatable where Element: Equatable {}
extension LossyArray: Hashable where Element: Hashable {}

extension LossyArray: Decodable where Element: Decodable {
    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // A failed decode doesn't move past the element; this does.
                _ = try container.decode(SkippedValue.self)
            }
        }
        wrappedValue = elements
    }
}

extension LossyArray: Encodable where Element: Encodable {
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    /// A missing lossy array reads as empty.
    public func decode<Element: Decodable>(_ type: LossyArray<Element>.Type, forKey key: Key) throws -> LossyArray<Element> {
        try decodeIfPresent(type, forKey: key) ?? LossyArray(wrappedValue: [])
    }
}

/// Reads any JSON value and keeps nothing.
private struct SkippedValue: Decodable {
    init(from decoder: Decoder) throws {}
}

// MARK: - Messages this build can't read

/// A request as the Mac received it.
public enum RemoteIncomingRequest: Sendable, Equatable {
    case request(RemoteRequestEnvelope)
    /// From a newer phone, most likely: answer `id` with `.unsupported`. `name` is the
    /// request's case name, for the log.
    case unreadable(id: UUID?, name: String?)
}

/// An event as the phone received it.
public enum RemoteIncomingEvent: Sendable, Equatable {
    case event(RemoteEvent)
    /// An answer this build can't read (a newer Mac's response): the request fails.
    case unreadableResponse(requestID: UUID, name: String?)
    /// An event this build doesn't know: ignored.
    case unknown(name: String?)
}

extension RemotePacket {
    /// The request, or what's known about one that didn't decode; nil for terminal bytes.
    public func readRequest() -> RemoteIncomingRequest? {
        guard case .message(let json) = self else { return nil }
        if let envelope = try? JSONDecoder.nemsRemote.decode(RemoteRequestEnvelope.self, from: json) {
            return .request(envelope)
        }
        let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
        let id = (object?["id"] as? String).flatMap(UUID.init(uuidString:))
        let name = (object?["request"] as? [String: Any])?.keys.first
        return .unreadable(id: id, name: name)
    }

    /// The event, or what's known about one that didn't decode; nil for terminal bytes.
    public func readEvent() -> RemoteIncomingEvent? {
        guard case .message(let json) = self else { return nil }
        if let event = try? JSONDecoder.nemsRemote.decode(RemoteEvent.self, from: json) {
            return .event(event)
        }
        let object = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
        let name = object?.keys.first
        // `.response(requestID:_:)` as Swift encodes it: {"response": {"requestID": …, "_1": {"<case>": …}}}.
        if name == "response", let body = object?["response"] as? [String: Any],
           let id = (body["requestID"] as? String).flatMap(UUID.init(uuidString:)) {
            return .unreadableResponse(requestID: id, name: (body["_1"] as? [String: Any])?.keys.first)
        }
        return .unknown(name: name)
    }
}
