import Foundation
import NemsProtocol

/// The newest phone⇄Mac protocol this build speaks. Bumped only for changes older builds
/// can't read at all; see `RemoteCompatibility.swift` for how versions, features and
/// lenient decoding keep different releases working together.
public let nemsRemoteProtocolVersion = 1

/// The phone or iPad, as it introduces itself.
public struct RemoteClientInfo: Codable, Sendable, Equatable {
    public var deviceID: UUID
    /// "Jamie's iPhone".
    public var name: String
    /// "iPhone", "iPad".
    public var kind: String
    /// "1.0 (12)".
    public var appVersion: String
    /// What it can read beyond the first release's packets (`acceptedByThisBuild`); nil
    /// from older phones. Older Macs ignore it.
    public var accepts: [String]?

    /// Terminal output compressed (`RemotePacket.compressedTerminalKind`).
    public static let compressedTerminal = "compressedTerminal"
    /// Terminal output held back when the phone falls behind (`RemoteFeature.terminalFlow`):
    /// it acknowledges what it got, and the screen comes afresh once it catches up.
    public static let terminalFlow = "terminalFlow"
    /// `RemotePacket.stream`: the browser's connections through the Mac (`RemoteFeature.webTunnel`).
    public static let webTunnel = "webTunnel"
    public static let acceptedByThisBuild = [compressedTerminal, terminalFlow, webTunnel]

    public init(deviceID: UUID, name: String, kind: String, appVersion: String, accepts: [String]? = RemoteClientInfo.acceptedByThisBuild) {
        self.deviceID = deviceID
        self.name = name
        self.kind = kind
        self.appVersion = appVersion
        self.accepts = accepts
    }

    public var acceptsCompressedTerminal: Bool { accepts?.contains(Self.compressedTerminal) == true }
    public var acceptsTerminalFlow: Bool { accepts?.contains(Self.terminalFlow) == true }
    public var acceptsWebTunnel: Bool { accepts?.contains(Self.webTunnel) == true }
}

/// A terminal size in cells.
public struct RemoteTerminalSize: Codable, Sendable, Equatable, Hashable {
    public var columns: UInt16
    public var rows: UInt16

    public init(columns: UInt16, rows: UInt16) {
        self.columns = columns
        self.rows = rows
    }
}

/// A request from the phone, with an id its answer carries back.
public struct RemoteRequestEnvelope: Codable, Sendable, Equatable {
    public var id: UUID
    public var request: RemoteRequest

    public init(id: UUID = UUID(), request: RemoteRequest) {
        self.id = id
        self.request = request
    }
}

/// What the phone asks the Mac. Each is answered with one `RemoteEvent.response`.
public enum RemoteRequest: Codable, Sendable, Equatable {
    // Connecting: exactly one of these first, right after the handshake.
    /// A device the Mac already knows.
    case hello(RemoteClientInfo)
    /// Pairing from the QR code: `proof` is `PairingProof.make(token:transcript:)`.
    case pair(RemoteClientInfo, proof: Data)

    /// Answered with `.overview`; newer overviews then arrive as `RemoteEvent.overview`.
    case subscribeOverview

    // Terminals (spec 7.3). Output arrives as `RemotePacket.terminal`, after a replay of
    // recent output; keys go back the same way.
    /// Shows the pane at the Mac's size, unless `fit` asks for this screen's size.
    case openTerminal(paneID: UUID, fit: RemoteTerminalSize?)
    case closeTerminal(paneID: UUID)
    /// "Fit to this screen" on (a size) or off (nil, back to the Mac's size).
    case fitTerminal(paneID: UUID, size: RemoteTerminalSize?)
    /// Quick replies and dictation: typed as one paste, then Return when `submit`.
    case typeText(paneID: UUID, text: String, submit: Bool)
    /// A photo for the agent in the pane: the Mac saves it to a file and pastes the file's
    /// path into the pane, which Claude Code and Codex attach as an image ("[Image #1]").
    /// `fileExtension` is "jpg" or "png". Answered with `.ok`.
    case pasteImage(paneID: UUID, data: Data, fileExtension: String)
    case searchHistory(HistoryQuery)

    // Tabs, notes and code: answered by the Nems app, so they need it running.
    case note(tabID: UUID)
    /// An image in the note, by the path in `RemoteNote.assets`.
    case noteAsset(tabID: UUID, path: String)
    case changes(paneID: UUID)
    case diff(paneID: UUID, path: String)
    /// The pane's folder, or a folder in it (relative path; "" for the top).
    case listFiles(paneID: UUID, path: String)
    case readFile(paneID: UUID, path: String)
    /// The readable feed of a pane running an agent.
    case feed(paneID: UUID)
    /// The same feed, as changes from what this device has (`RemoteFeature.feedChanges`):
    /// answered with `.feedChanges`, or `.feed` when what it has doesn't line up.
    case feedChanges(paneID: UUID, known: RemoteFeedKnown)
    /// The picture of a feed item that's an `.image`, by the item's id
    /// (`RemoteFeature.feedImages`). Answered with `.asset` (as the agent's log has it:
    /// PNG, JPEG, GIF or WebP).
    case feedImage(paneID: UUID, itemID: String)

    case newTab(workspaceID: UUID, command: String?)
    case closeTab(tabID: UUID)
    /// Splits beside (`vertical: false`) or below the pane; iPad only in the design.
    case splitPane(paneID: UUID, vertical: Bool, command: String?)
    case closePane(paneID: UUID)
    case setKeepAwake(RemoteKeepAwake.Mode)
    /// Writes the tab's note, if it's still `replacing` on the Mac: answered with the saved
    /// `.note`, or `.noteConflict` with the Mac's version when it changed there meanwhile.
    case saveNote(tabID: UUID, markdown: String, replacing: String)
    /// A photo or pasted image for the tab's note: the Mac saves it in the note's
    /// `assets/` folder, as its own editor does, and answers `.noteImageAdded` with the
    /// path to link (`![](assets/image-1a2b3c4d.jpg)`). `fileExtension`: "jpg" or "png".
    case addNoteImage(tabID: UUID, data: Data, fileExtension: String)
    /// Commits exactly these changed files of the pane's repository (renames with their
    /// old path); anything else staged stays staged. Answered with `.committed`.
    case commit(paneID: UUID, message: String, paths: [String])
    /// Has the tab's coding agent (`RemoteChanges.messageAgent`) write a short commit
    /// message for these changed files, as the Mac's Review panel does. Answered with
    /// `.commitMessage`; it can take a while (`answerTimeout`).
    case writeCommitMessage(paneID: UUID, paths: [String])
    /// Pushes the pane's branch to its upstream (or, without one, to its push remote,
    /// setting it as upstream), as the Mac's Review panel does. Answered with `.pushed`.
    case push(paneID: UUID)
    /// A fresh relay pairing code, for a device that's paired and connected on the local
    /// network but not signed in to the relay (signed out, or paired without it): it
    /// claims the code and can reach the Mac from anywhere again. Answered with
    /// `.relayAccess`.
    case relayAccess

    /// The browser pane's page as a picture, at most `maxWidth` pixels wide. With the
    /// `imageID` of the last frame as `after`, the image is left out while it's the same.
    /// Answered with `.browserFrame`.
    case browserFrame(paneID: UUID, maxWidth: Int, after: String?)
    /// Taps, scrolls, types or navigates in a browser pane; answered with the
    /// `.browserFrame` after it.
    case browserAction(paneID: UUID, RemoteBrowserAction, maxWidth: Int)
    /// The pane's cookies that a request to `url` would send, so the phone's browser is
    /// signed in like the pane while it follows an agent there (`RemoteFeature.browserMirror`).
    /// Answered with `.cookies`.
    case browserCookies(paneID: UUID, url: String)
    /// A TCP connection from this Mac to `host:port`, for the phone's browser
    /// (`RemoteFeature.webTunnel`). `id` is the phone's, unique while it's open; bytes then
    /// go both ways as `RemotePacket.stream`. Answered with `.ok` once connected.
    case openStream(id: UInt32, host: String, port: UInt16)
    /// Whether this Mac trusts a site's certificate chain (DER, leaf first) for `host`:
    /// local sites like `*.test` are signed by authorities only the Mac trusts (Laravel
    /// Herd, mkcert). Answered with `.ok`, or `.failure` saying why not.
    case checkCertificate(host: String, chain: [Data])

    /// A workspace's icon by `RemoteWorkspace.iconID`, which the phone keeps
    /// (`RemoteFeature.workspaceIcons`). Answered with `.asset` (PNG).
    case workspaceIcon(id: String)

    /// APNs device token, for notifications through the relay.
    case registerPushToken(Data)
    /// Which alerts this device wants; sent on connecting and when changed. Answered
    /// with `.ok`.
    case setNotifications(RemoteNotificationPreferences)
    /// How much terminal output has reached this phone since it connected: the sealed
    /// records' bytes, all panes. Not answered; sent by `RemoteClientCore` itself.
    case received(bytes: Int)

    /// Changes something on the Mac; refused for read-only devices.
    public var needsFullAccess: Bool {
        switch self {
        case .hello, .pair, .subscribeOverview, .openTerminal, .closeTerminal, .searchHistory,
             .note, .noteAsset, .changes, .diff, .listFiles, .readFile, .feed, .feedChanges, .feedImage, .registerPushToken,
             .setNotifications, .relayAccess, .browserFrame, .received, .workspaceIcon:
            false
        // Cookies are sign-ins, and a stream reaches anything the Mac can.
        case .browserCookies, .openStream, .checkCertificate,
             .browserAction, .fitTerminal, .typeText, .pasteImage, .newTab, .closeTab, .splitPane, .closePane, .setKeepAwake,
             .saveNote, .addNoteImage, .commit, .writeCommitMessage, .push:
            true
        }
    }

    /// How long to wait for the answer, in seconds: an agent writing a commit message
    /// may take a couple of minutes, everything else is quick.
    public var answerTimeout: TimeInterval {
        if case .writeCommitMessage = self { return 130 }
        return 30
    }

    /// Answered by the Nems app rather than the background server.
    public var isForApp: Bool {
        switch self {
        case .note, .noteAsset, .changes, .diff, .listFiles, .readFile, .browserFrame, .browserAction,
             .browserCookies, .newTab, .closeTab, .splitPane, .closePane, .setKeepAwake, .saveNote, .addNoteImage, .commit,
             .writeCommitMessage, .push:
            true
        // The transcript comes from the agent's log, which the server reads itself: it
        // shows while the app is closed, like the terminal.
        case .hello, .pair, .subscribeOverview, .openTerminal, .closeTerminal, .fitTerminal,
             .typeText, .pasteImage, .searchHistory, .registerPushToken, .setNotifications, .feed, .feedChanges, .feedImage, .relayAccess,
             .received, .openStream, .checkCertificate, .workspaceIcon:
            false
        }
    }
}

/// The answer to one request.
public enum RemoteResponse: Codable, Sendable, Equatable {
    case ok
    case overview(RemoteOverview)
    /// The size the pane shows at (the Mac's, or this screen's when fitted).
    case terminalOpened(paneID: UUID, size: RemoteTerminalSize)
    case historyResults([HistoryHit])
    case note(RemoteNote)
    case asset(Data)
    case changes(RemoteChanges)
    case diff(RemoteDiff)
    case files([RemoteFileEntry])
    case file(RemoteFileContent)
    case feed([RemoteFeedItem])
    case feedChanges(RemoteFeedDelta)
    case tabOpened(tabID: UUID, paneID: UUID)
    /// The note changed on the Mac since the phone loaded it: the Mac's version, unsaved
    /// over.
    case noteConflict(RemoteNote)
    /// Where `addNoteImage` saved the image, relative to the note: "assets/….jpg".
    case noteImageAdded(path: String)
    /// The commit's summary line, as git printed it.
    case committed(summary: String)
    /// What `writeCommitMessage` came up with: one line.
    case commitMessage(String)
    /// What was pushed where ("Pushed main to origin/main.").
    case pushed(summary: String)
    /// The Mac's relay, its id there, and a one-time code to claim.
    case relayAccess(url: URL, hostID: String, code: String)
    case paneOpened(paneID: UUID)
    case browserFrame(RemoteBrowserFrame)
    case cookies([RemoteCookie])
    /// The device may only watch (spec 7.3, safety).
    case denied(String)
    /// Not available yet, or needs the Nems app on the Mac.
    case unavailable(String)
    case failure(String)
    /// This Mac's version of Nems can't do that (a request from a newer phone, or for a
    /// feature it doesn't list): update Nems on the Mac.
    case unsupported(String)
}

/// What the Mac sends the phone.
public enum RemoteEvent: Codable, Sendable, Equatable {
    /// After `hello` or `pair` succeeded.
    case welcome(RemoteMacInfo, protocolVersion: Int)
    case response(requestID: UUID, RemoteResponse)
    /// The layout or a state changed (after `subscribeOverview`).
    case overview(RemoteOverview)
    /// A live session changed (state, size, last line): faster than a whole overview.
    case terminal(paneID: UUID, RemoteTerminalInfo)
    /// The pane shows at a new size (the Mac resized it, or fitting ended).
    case terminalResized(paneID: UUID, size: RemoteTerminalSize)
    case terminalExited(paneID: UUID, status: Int32)
    /// The Mac changed what this device may do.
    case accessChanged(RemoteAccess)
    /// The Mac removed this device; it must pair again.
    case unpaired
}

// MARK: - Inside the Mac: the app and the background server

/// From the Nems app to the background server, about remote access. Sent as JSON in
/// `ClientMessage.remote`.
public enum RemoteAppMessage: Codable, Sendable, Equatable {
    /// The local network's switch.
    case setEnabled(Bool)
    /// The "From anywhere" switch.
    case setAnywhereEnabled(Bool)
    /// Settings shows or stops showing the code to type; it renews only while shown.
    /// Answered with `RemoteServerMessage.pairingCode`.
    case showPairingCode(Bool)
    /// "New code": also lifts the pause after wrong tries.
    case newPairingCode
    /// Answered with `RemoteServerMessage.pairingInvitation`.
    case startPairing(macName: String)
    case cancelPairing
    case setAccess(deviceID: UUID, RemoteAccess)
    case removeDevice(UUID)
    /// The layout as the app knows it; the server adds the live sessions and keeps it,
    /// so a phone still sees the tabs while the app is closed.
    case publishOverview(RemoteOverview)
    /// The answer to a forwarded `RemoteServerMessage.request`.
    case reply(requestID: UUID, RemoteResponse)
    /// Answered with `RemoteServerMessage.log`.
    case loadLog(limit: Int)
    case clearLog
    /// Use this relay for access from anywhere (nil: local network only). The key is
    /// the relay's registration key, needed once to register this Mac.
    case setRelay(url: URL?, registrationKey: String?)
    /// The Nems account signed in on the Mac (nil token: signed out), for the relay pass.
    /// Sent after every account check; the server then asks the website for a pass if
    /// it has none or the last one was refused.
    case setAccount(websiteURL: URL?, token: String?)
}

/// From the background server to the Nems app. Sent as JSON in `ServerMessage.remote`.
public enum RemoteServerMessage: Codable, Sendable, Equatable {
    case status(RemoteHostStatus)
    case pairingInvitation(PairingInvitation)
    /// The code to type on a phone. For the Mac's app only, never part of the status.
    case pairingCode(RemotePairingCode)
    /// A device scanned the code and paired.
    case paired(RemoteDevice)
    /// A request only the app can answer; reply with `RemoteAppMessage.reply`.
    case request(requestID: UUID, device: RemoteDevice, RemoteRequest)
    case log([RemoteLogEntry])
    case logEntry(RemoteLogEntry)
}

extension JSONEncoder {
    /// Dates as milliseconds, like the rest of the Nems wire formats.
    public static let nemsRemote: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()
}

extension JSONDecoder {
    public static let nemsRemote: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()
}
