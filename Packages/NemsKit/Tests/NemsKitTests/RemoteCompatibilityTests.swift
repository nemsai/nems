import Foundation
import CryptoKit
import Testing
@testable import NemsProtocol
@testable import NemsRemote

/// A phone and a Mac on different releases of Nems: the version handshake, features,
/// lenient decoding, and the messages of every past release (Fixtures/).
struct RemoteCompatibilityTests {
    // MARK: - Handshake

    private let macID = UUID()
    private let macIdentity = RemoteIdentity()

    private func clientHello(version: Int, oldest: Int?) throws -> Data {
        let hello = RemoteHandshake.ClientHello(
            protocolVersion: version,
            oldestProtocolVersion: oldest,
            deviceID: UUID(),
            macID: macID,
            staticKey: RemoteIdentity().publicKey,
            ephemeralKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        )
        return try JSONEncoder.nemsRemote.encode(hello)
    }

    @Test func aPhoneOnTheSameVersionConnects() throws {
        let responder = RemoteHandshake.Responder(identity: macIdentity, macID: macID)
        _ = try responder.respond(to: clientHello(version: nemsRemoteProtocolVersion, oldest: nemsRemoteOldestProtocolVersion))
        // Phones from before version ranges sent only their version.
        _ = try responder.respond(to: clientHello(version: nemsRemoteProtocolVersion, oldest: nil))
    }

    @Test func aPhoneTooNewForThisMacGetsARefusalThatSaysUpdateTheMac() throws {
        let responder = RemoteHandshake.Responder(identity: macIdentity, macID: macID)
        let newer = nemsRemoteProtocolVersion + 1
        do {
            _ = try responder.respond(to: clientHello(version: newer, oldest: newer))
            Issue.record("A phone that only speaks a newer version was let in")
        } catch let refusal as RemoteHandshakeRefusal {
            // Seen from the Mac: the Mac is the one behind.
            #expect(refusal.mismatch.isOursTooOld)
            let reply = try JSONDecoder.nemsRemote.decode(RemoteHandshake.ServerHello.self, from: refusal.reply)
            #expect(reply.isRefusal == true)
            #expect(reply.protocolVersion == nemsRemoteProtocolVersion)
        }
    }

    @Test func aRefusalTellsThePhoneWhichSideToUpdate() throws {
        let initiator = RemoteHandshake.Initiator(identity: RemoteIdentity(), deviceID: UUID(), macID: macID, expectedMacKey: macIdentity.publicKey)
        func answer(version: Int, oldest: Int?, refusal: Bool?) throws -> Data {
            try JSONEncoder.nemsRemote.encode(RemoteHandshake.ServerHello(
                protocolVersion: version,
                oldestProtocolVersion: oldest,
                macID: macID,
                staticKey: macIdentity.publicKey,
                ephemeralKey: Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation,
                isRefusal: refusal
            ))
        }

        // A Mac that moved past every version this phone speaks: update the phone.
        let newer = nemsRemoteProtocolVersion + 2
        #expect(throws: RemoteCryptoError.incompatibleVersion(RemoteVersionMismatch(theirs: newer, theirOldest: newer))) {
            try initiator.finish(serverHelloRecord: answer(version: newer, oldest: newer, refusal: nil))
        }
        #expect(RemoteVersionMismatch(theirs: newer, theirOldest: newer).isOursTooOld)

        // An older Mac that refused this phone: the Mac is behind.
        let older = RemoteVersionMismatch(theirs: nemsRemoteProtocolVersion - 1, theirOldest: nemsRemoteProtocolVersion - 1)
        #expect(!older.isOursTooOld)

        // A refusal never gives keys, whatever the versions say.
        #expect(throws: RemoteCryptoError.self) {
            try initiator.finish(serverHelloRecord: answer(version: nemsRemoteProtocolVersion, oldest: nemsRemoteOldestProtocolVersion, refusal: true))
        }
        // A Mac from before version ranges, on our version, is fine.
        _ = try initiator.finish(serverHelloRecord: answer(version: nemsRemoteProtocolVersion, oldest: nil, refusal: nil))
    }

    @Test func theAgreedVersionIsTheNewestBothSpeak() {
        #expect(RemoteProtocol.agreedVersion(theirs: nemsRemoteProtocolVersion, theirOldest: 1) == nemsRemoteProtocolVersion)
        #expect(RemoteProtocol.agreedVersion(theirs: nemsRemoteProtocolVersion + 5, theirOldest: 1) == nemsRemoteProtocolVersion)
        #expect(RemoteProtocol.agreedVersion(theirs: nemsRemoteProtocolVersion + 5, theirOldest: nemsRemoteProtocolVersion + 1) == nil)
        #expect(RemoteProtocol.agreedVersion(theirs: nemsRemoteOldestProtocolVersion - 1, theirOldest: nil) == nil)
    }

    // MARK: - Features

    @Test func featuresDecideWhatThePhoneOffers() throws {
        var mac = RemoteMacInfo(id: UUID(), name: "Mac", features: [.terminals, RemoteFeature("teleport")])
        #expect(mac.supports(.terminals))
        #expect(!mac.supports(.feed))
        // Unknown names survive the round trip.
        let decoded = try JSONDecoder.nemsRemote.decode(RemoteMacInfo.self, from: JSONEncoder.nemsRemote.encode(mac))
        #expect(decoded.features?.contains(RemoteFeature("teleport")) == true)
        // A Mac that predates the list can do what version 1 could.
        mac.features = nil
        #expect(mac.supports(.search))
        #expect(!mac.supports(.feed))
        #expect(RemoteRequest.feed(paneID: UUID()).feature == .feed)
    }

    /// Editing notes and committing came after version 1: a Mac from before doesn't list
    /// them, so the phone keeps those controls hidden, and they change the Mac.
    @Test func editingNotesAndCommittingNeedAMacThatOffersThem() throws {
        let save = RemoteRequest.saveNote(tabID: UUID(), markdown: "# Plan", replacing: "")
        let commit = RemoteRequest.commit(paneID: UUID(), message: "Fix it", paths: ["a.swift", "b.swift"])
        #expect(save.feature == .editNotes)
        #expect(commit.feature == .commit)
        let push = RemoteRequest.push(paneID: UUID())
        #expect(push.feature == .push)
        #expect(RemoteRequest.relayAccess.feature == .relayAccess)
        #expect(!RemoteRequest.relayAccess.needsFullAccess)
        #expect(!RemoteRequest.relayAccess.isForApp)
        for request in [save, commit, push] {
            #expect(request.needsFullAccess)
            #expect(request.isForApp)
            #expect(try JSONDecoder.nemsRemote.decode(RemoteRequest.self, from: JSONEncoder.nemsRemote.encode(request)) == request)
        }
        let old = RemoteMacInfo(id: UUID(), name: "Mac", features: nil)
        #expect(!old.supports(.editNotes))
        #expect(!old.supports(.commit))
        let new = RemoteMacInfo(id: UUID(), name: "Mac", features: RemoteFeature.offeredByThisBuild)
        #expect(new.supports(.editNotes))
        #expect(new.supports(.commit))
        for response in [RemoteResponse.committed(summary: "[main 1a2b3c4] Fix it"),
                         RemoteResponse.pushed(summary: "Pushed main to origin/main."),
                         RemoteResponse.relayAccess(url: URL(string: "https://relay.example")!, hostID: "host_1", code: "ABC123"),
                         .noteConflict(RemoteNote(tabID: UUID(), markdown: "Mac's"))] {
            #expect(try JSONDecoder.nemsRemote.decode(RemoteResponse.self, from: JSONEncoder.nemsRemote.encode(response)) == response)
        }
    }

    /// Browser panes came later: they are a list of their own in each tab (so older
    /// phones only see terminals), a tab from an older Mac has none, and seeing or using
    /// one needs a Mac that offers them.
    @Test func browserPanesNeedAMacThatOffersThem() throws {
        let paneID = UUID()
        let frame = RemoteRequest.browserFrame(paneID: paneID, maxWidth: 1170, after: "abc")
        let tap = RemoteRequest.browserAction(paneID: paneID, .tap(x: 0.5, y: 0.25), maxWidth: 1170)
        #expect(frame.feature == .browser)
        #expect(tap.feature == .browser)
        #expect(!frame.needsFullAccess)
        #expect(tap.needsFullAccess)
        #expect(frame.isForApp && tap.isForApp)
        #expect(!RemoteMacInfo(id: UUID(), name: "Mac", features: nil).supports(.browser))
        #expect(RemoteMacInfo(id: UUID(), name: "Mac", features: RemoteFeature.offeredByThisBuild).supports(.browser))
        let actions: [RemoteBrowserAction] = [.tap(x: 0, y: 1), .scroll(x: 0.5, y: 0.5, dx: 0, dy: 300), .text("hi"), .key("Enter"),
                                              .open("localhost:3000"), .back, .forward, .reload]
        for request in [frame] + actions.map({ RemoteRequest.browserAction(paneID: paneID, $0, maxWidth: 800) }) {
            #expect(try JSONDecoder.nemsRemote.decode(RemoteRequest.self, from: JSONEncoder.nemsRemote.encode(request)) == request)
        }
        let response = RemoteResponse.browserFrame(RemoteBrowserFrame(
            paneID: paneID, url: "http://localhost:3000/", title: "App", isLoading: false, canGoBack: true, canGoForward: false,
            imageID: "abc", image: Data([1, 2, 3]), viewportWidth: 800, viewportHeight: 600, isEditing: true, driver: "Claude Code"
        ))
        #expect(try JSONDecoder.nemsRemote.decode(RemoteResponse.self, from: JSONEncoder.nemsRemote.encode(response)) == response)

        // A tab from a Mac without browser panes.
        var tab = try #require(try json(RemoteTab(id: UUID(), title: "api")) as? [String: Any])
        tab.removeValue(forKey: "browsers")
        #expect(try decode(RemoteTab.self, from: tab).browsers.isEmpty)
        // A tab with one, as an older phone reads it: still the same terminals.
        let withBrowser = RemoteTab(id: UUID(), title: "web", browsers: [RemoteBrowserPane(id: paneID, frame: .whole, url: "http://localhost:3000/", title: "App")])
        let decoded = try JSONDecoder.nemsRemote.decode(RemoteTab.self, from: JSONEncoder.nemsRemote.encode(withBrowser))
        #expect(decoded == withBrowser)
        #expect(decoded.panes.isEmpty)
    }

    // MARK: - Lenient decoding

    private func json(_ value: some Encodable) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder.nemsRemote.encode(value))
    }

    private func decode<T: Decodable>(_ type: T.Type, from object: Any) throws -> T {
        try JSONDecoder.nemsRemote.decode(type, from: JSONSerialization.data(withJSONObject: object))
    }

    @Test func anOverviewFromANewerMacStillShows() throws {
        let overview = RemoteFixtures.overview
        var object = try #require(try json(overview) as? [String: Any])
        var workspaces = try #require(object["workspaces"] as? [[String: Any]])
        // A workspace this build can't read is left out; the others stay.
        workspaces.insert(["id": "not a uuid", "shape": "hexagon"], at: 0)
        // A new agent state, block kind and keep-awake mode, a field nobody knows.
        var workspace = workspaces[1]
        var tabs = try #require(workspace["tabs"] as? [[String: Any]])
        var panes = try #require(tabs[0]["panes"] as? [[String: Any]])
        var terminal = try #require(panes[0]["terminal"] as? [String: Any])
        var agent = try #require(terminal["agent"] as? [String: Any])
        agent["state"] = "paused"
        agent["kind"] = "review"
        terminal["agent"] = agent
        terminal["gpuUsage"] = 0.4
        panes[0]["terminal"] = terminal
        tabs[0]["panes"] = panes
        workspace["tabs"] = tabs
        workspaces[1] = workspace
        object["workspaces"] = workspaces
        var mac = try #require(object["mac"] as? [String: Any])
        mac["keepAwake"] = ["mode": ["whileCharging": [:]], "summary": "While charging"]
        mac["access"] = "admin"
        object["mac"] = mac

        let decoded = try decode(RemoteOverview.self, from: object)
        #expect(decoded.workspaces.count == overview.workspaces.count)
        let status = try #require(decoded.workspaces[0].tabs[0].panes[0].terminal?.agent)
        #expect(status.state == .idle)
        #expect(status.kind == nil)
        #expect(decoded.mac.keepAwake.mode == .off)
        #expect(decoded.mac.keepAwake.summary == "While charging")
        #expect(decoded.mac.access == .readOnly)
    }

    @Test func diffsAndFeedsFromANewerMacStillShow() throws {
        var diff = try #require(try json(RemoteFixtures.diff) as? [String: Any])
        var hunks = try #require(diff["hunks"] as? [[String: Any]])
        var lines = try #require(hunks[0]["lines"] as? [[String: Any]])
        lines[0]["kind"] = "moved"
        lines.append(["garbage": true])
        hunks[0]["lines"] = lines
        diff["hunks"] = hunks
        let decoded = try decode(RemoteDiff.self, from: diff)
        #expect(decoded.hunks[0].lines.count == RemoteFixtures.diff.hunks[0].lines.count)
        #expect(decoded.hunks[0].lines[0].kind == .context)

        let item = ["id": "1", "at": 1_700_000_000_000, "content": ["hologram": ["_0": "hi"]]] as [String: Any]
        #expect(try decode(RemoteFeedItem.self, from: item).content == .unknown)
    }

    @Test func aRequestTheMacCantReadStillHasItsID() throws {
        let id = UUID()
        let json = Data(#"{"id":"\#(id.uuidString)","request":{"teleport":{"to":"Mars"}}}"#.utf8)
        #expect(RemotePacket.message(json).readRequest() == .unreadable(id: id, name: "teleport"))
        let known = RemoteRequestEnvelope(request: .subscribeOverview)
        #expect(RemotePacket.request(known).readRequest() == .request(known))
    }

    @Test func anAnswerThePhoneCantReadFailsOnlyItsRequest() throws {
        let id = UUID()
        let encoded = try JSONEncoder.nemsRemote.encode(RemoteEvent.response(requestID: id, .ok))
        let text = try #require(String(data: encoded, encoding: .utf8))
        #expect(text.contains(#""ok""#))
        let future = Data(text.replacingOccurrences(of: #""ok""#, with: #""hologram""#).utf8)
        #expect(RemotePacket.message(future).readEvent() == .unreadableResponse(requestID: id, name: "hologram"))
        #expect(RemotePacket.message(Data(#"{"weather":{"_0":"sunny"}}"#.utf8)).readEvent() == .unknown(name: "weather"))
    }

    // MARK: - Past releases

    /// Every message a released build sent must still decode, exactly (no fallbacks):
    /// a new required field or a renamed case fails here.
    @Test func everyMessageOfPastReleasesStillDecodes() throws {
        let folder = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        let releases = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(!releases.isEmpty)
        var checked = 0
        for release in releases {
            for file in try FileManager.default.contentsOfDirectory(at: release, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                let data = try Data(contentsOf: file)
                let name = "\(release.lastPathComponent)/\(file.lastPathComponent)"
                if file.lastPathComponent.hasPrefix("request-") {
                    guard case .request = RemotePacket.message(data).readRequest() else {
                        Issue.record("\(name) no longer decodes")
                        continue
                    }
                } else {
                    guard case .event = RemotePacket.message(data).readEvent() else {
                        Issue.record("\(name) no longer decodes")
                        continue
                    }
                }
                checked += 1
            }
        }
        #expect(checked >= RemoteFixtures.requests.count + RemoteFixtures.events.count)
    }

    /// Writes this release's messages into Fixtures/v<version>; run once per release with
    /// NEMS_WRITE_FIXTURES=1 and commit the files.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NEMS_WRITE_FIXTURES"] == "1"))
    func writeFixturesForThisRelease() throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/v\(nemsRemoteProtocolVersion)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for (name, request) in RemoteFixtures.requests {
            try encoder.encode(RemoteRequestEnvelope(id: RemoteFixtures.id, request: request)).write(to: folder.appending(path: "request-\(name).json"))
        }
        for (name, event) in RemoteFixtures.events {
            try encoder.encode(event).write(to: folder.appending(path: "event-\(name).json"))
        }
    }
}

/// One of everything the phone and the Mac send each other.
enum RemoteFixtures {
    static let id = UUID(uuidString: "6F1C2B9A-3D4E-4F50-8A61-7B8C9D0E1F20")!
    static let date = Date(timeIntervalSince1970: 1_762_500_000)

    static let agent = AgentStatus(agent: "Claude Code", app: "claude-code", state: .blocked, kind: .permission, message: "Run tests?", title: "fix auth", progress: 40, since: date)

    static let overview = RemoteOverview(
        mac: RemoteMacInfo(id: id, name: "MacBook Pro", model: "Mac15,6", keepAwake: RemoteKeepAwake(mode: .until(date), summary: "Until 21:51"), access: .full, isAppRunning: true),
        groups: [RemoteGroup(id: id, name: "Client A")],
        workspaces: [
            RemoteWorkspace(id: id, name: "api-server", colorHex: "#2F6E5E", path: "/Users/me/api-server", branch: "main", groupID: id, tabs: [
                RemoteTab(id: id, title: "fix auth", isPinned: true, panes: [
                    RemotePane(id: id, frame: RemoteRect(x: 0, y: 0, width: 0.5, height: 1), workingDirectory: "/Users/me/api-server", isSandboxed: true,
                               changes: RemoteChangeCount(files: 2, added: 15, removed: 5),
                               terminal: RemoteTerminalInfo(foregroundProcess: "claude", currentDirectory: "/Users/me/api-server", columns: 132, rows: 40, startedAt: date, exitStatus: nil, agent: agent, lastLine: "Run tests?", runningCommand: "claude", lastCommand: "pnpm test", lastCommandAt: date)),
                ], focusedPaneID: id, hasNote: true),
            ], selectedTabID: id),
        ],
        updatedAt: date
    )

    static let diff = RemoteDiff(paneID: id, path: "src/auth/redirect.ts", hunks: [
        .init(header: "@@ -18,9 +18,17 @@", lines: [
            .init(kind: .context, text: "export function redirect(req, res) {", oldNumber: 18, newNumber: 18),
            .init(kind: .removed, text: "  return res.redirect('/')", oldNumber: 19),
            .init(kind: .added, text: "  return res.redirect(next)", newNumber: 19),
        ]),
    ], language: "ts")

    static let requests: [(String, RemoteRequest)] = [
        ("hello", .hello(RemoteClientInfo(deviceID: id, name: "iPhone", kind: "iPhone", appVersion: "1.0 (1)"))),
        ("pair", .pair(RemoteClientInfo(deviceID: id, name: "iPhone", kind: "iPhone", appVersion: "1.0 (1)"), proof: Data([1, 2, 3]))),
        ("subscribeOverview", .subscribeOverview),
        ("openTerminal", .openTerminal(paneID: id, fit: RemoteTerminalSize(columns: 60, rows: 30))),
        ("closeTerminal", .closeTerminal(paneID: id)),
        ("fitTerminal", .fitTerminal(paneID: id, size: nil)),
        ("typeText", .typeText(paneID: id, text: "continue", submit: true)),
        ("searchHistory", .searchHistory(HistoryQuery(text: "git", workspaceIDs: [id], agent: "claude", since: date, until: date, commandsOnly: true, limit: 50))),
        ("note", .note(tabID: id)),
        ("noteAsset", .noteAsset(tabID: id, path: "images/a.png")),
        ("changes", .changes(paneID: id)),
        ("diff", .diff(paneID: id, path: "a.swift")),
        ("listFiles", .listFiles(paneID: id, path: "")),
        ("readFile", .readFile(paneID: id, path: "a.swift")),
        ("feed", .feed(paneID: id)),
        ("newTab", .newTab(workspaceID: id, command: "claude")),
        ("closeTab", .closeTab(tabID: id)),
        ("splitPane", .splitPane(paneID: id, vertical: true, command: nil)),
        ("closePane", .closePane(paneID: id)),
        ("setKeepAwake", .setKeepAwake(.untilAgentsFinish)),
        ("registerPushToken", .registerPushToken(Data([9, 9]))),
    ]

    static let events: [(String, RemoteEvent)] = [
        ("welcome", .welcome(overview.mac, protocolVersion: nemsRemoteProtocolVersion)),
        ("overview", .overview(overview)),
        ("terminal", .terminal(paneID: id, overview.workspaces[0].tabs[0].panes[0].terminal!)),
        ("terminalResized", .terminalResized(paneID: id, size: RemoteTerminalSize(columns: 80, rows: 24))),
        ("terminalExited", .terminalExited(paneID: id, status: 0)),
        ("accessChanged", .accessChanged(.readOnly)),
        ("unpaired", .unpaired),
        ("response-ok", .response(requestID: id, .ok)),
        ("response-overview", .response(requestID: id, .overview(overview))),
        ("response-terminalOpened", .response(requestID: id, .terminalOpened(paneID: id, size: RemoteTerminalSize(columns: 132, rows: 40)))),
        ("response-historyResults", .response(requestID: id, .historyResults([HistoryHit(id: 1, session: id, at: date, isCommand: true, text: "git status", workspaceID: id, workspace: "api-server", tab: "fix auth", agent: nil, directory: "/Users/me")]))),
        ("response-note", .response(requestID: id, .note(RemoteNote(tabID: id, markdown: "# Fix", assets: ["a.png"], editedAt: date)))),
        ("response-asset", .response(requestID: id, .asset(Data([0xFF, 0xD8])))),
        ("response-changes", .response(requestID: id, .changes(RemoteChanges(paneID: id, repositoryRoot: "/Users/me/api-server", branch: "main", files: [
            RemoteFileChange(path: "src/a.ts", oldPath: "src/b.ts", kind: .renamed, isStaged: true, added: 3, removed: 1),
        ])))),
        ("response-diff", .response(requestID: id, .diff(diff))),
        ("response-files", .response(requestID: id, .files([RemoteFileEntry(path: "src", name: "src", isDirectory: true, size: nil, modifiedAt: date)]))),
        ("response-file", .response(requestID: id, .file(RemoteFileContent(path: "a.swift", text: "let a = 1", language: "swift")))),
        ("response-feed", .response(requestID: id, .feed([
            RemoteFeedItem(id: "1", at: date, content: .agentMessage("Done")),
            RemoteFeedItem(id: "2", at: date, content: .approval(title: "Run a command", command: "rm -rf .cache", choices: [RemoteChoice(label: "Approve", keys: "1")])),
        ]))),
        ("response-tabOpened", .response(requestID: id, .tabOpened(tabID: id, paneID: id))),
        ("response-paneOpened", .response(requestID: id, .paneOpened(paneID: id))),
        ("response-denied", .response(requestID: id, .denied("Read only"))),
        ("response-unavailable", .response(requestID: id, .unavailable("Open Nems"))),
        ("response-failure", .response(requestID: id, .failure("No such pane"))),
        ("response-unsupported", .response(requestID: id, .unsupported("Update Nems on your Mac"))),
    ]
}
