import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

/// A sandboxed session can't reach past its sandbox through Nems itself: not through the
/// server's socket, Nems's own files, or what the `nems` tool asks the app to do.
@Suite(.serialized) struct SandboxContainmentTests {
    /// A short folder: socket paths must fit in 104 bytes.
    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "ns-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return URL(fileURLWithPath: SandboxProfile.resolved(root.path))
    }

    private let modes: [(SandboxPolicy.Network, SandboxPolicy.ReadAccess, SandboxPolicy.WriteAccess)] = {
        var modes: [(SandboxPolicy.Network, SandboxPolicy.ReadAccess, SandboxPolicy.WriteAccess)] = []
        for network in [SandboxPolicy.Network.open, .off, .allowlist] {
            for read in [SandboxPolicy.ReadAccess.everywhere, .allowedOnly] {
                for write in [SandboxPolicy.WriteAccess.everywhere, .folderOnly] { modes.append((network, read, write)) }
            }
        }
        return modes
    }()

    // MARK: - The profile

    @Test func guardRulesComeLastInEveryMode() {
        let shield = SandboxProfile.Guard(
            privateDirectories: ["/nems-data"],
            readableInside: ["/nems-data/shell-integration"],
            unwritable: ["/Applications/Nems.app"],
            blockedSockets: ["/nems-data/server.sock"],
            paneSocket: "/nems-data/panes/abc.sock"
        )
        let guardLines = SandboxProfile.guardRules(shield)
        #expect(guardLines.contains("(deny file-read-data file-read-xattr file-write* (subpath \"/nems-data\"))"))
        #expect(guardLines.last == "(allow network-outbound (remote unix-socket (path-literal \"/nems-data/panes/abc.sock\")))")
        for (network, read, write) in modes {
            let policy = SandboxPolicy(workspace: "/work", writablePaths: [], network: network, allowedHosts: [],
                                       readAccess: read, writeAccess: write,
                                       rules: [SandboxRule(path: "/nems-data", access: .readWrite)])
            let lines = SandboxProfile.make(for: policy, guard: shield).split(separator: "\n").map(String.init)
            // Last, so not even a rule for the folder itself gives it back.
            #expect(Array(lines.suffix(guardLines.count)) == guardLines, "network \(network), read \(read), write \(write)")
        }
    }

    @Test func accessFollowsTheGuard() {
        let shield = SandboxProfile.Guard(privateDirectories: ["/nems-data"], readableInside: ["/nems-data/shell-integration"], unwritable: ["/Applications/Nems.app"])
        let policy = SandboxPolicy(workspace: "/work", writablePaths: [], network: .open, allowedHosts: [], readAccess: .everywhere, writeAccess: .everywhere)
        #expect(SandboxProfile.access(to: "/nems-data/remote/identity.key", under: policy, guard: shield) == (false, false))
        #expect(SandboxProfile.access(to: "/nems-data/shell-integration/zsh/.zshenv", under: policy, guard: shield) == (true, false))
        #expect(SandboxProfile.access(to: "/Applications/Nems.app/Contents/MacOS/Nems", under: policy, guard: shield) == (true, false))
        #expect(SandboxProfile.access(to: "/work/file", under: policy, guard: shield) == (true, true))
    }

    /// The real sandbox, with the most open policy there is: Nems's files and sockets stay
    /// out of reach, the pane's own socket and the shell integration don't.
    @Test func realSandboxKeepsNemsOutOfReach() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appending(path: "d")
        let workspace = root.appending(path: "ws")
        let integration = data.appending(path: "shell-integration")
        for folder in [data.appending(path: "remote"), data.appending(path: "panes"), integration, workspace] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("secret".utf8).write(to: data.appending(path: "remote/identity.key"))
        try Data("echo integration-ran\n".utf8).write(to: integration.appending(path: "x.sh"))

        let main = data.appending(path: "server.sock").path
        let mine = data.appending(path: "panes/mine.sock").path
        let other = data.appending(path: "panes/other.sock").path
        let listeners = try [main, mine, other].map { try Greeter(path: $0) }
        defer { listeners.forEach { $0.stop() } }

        let policy = SandboxPolicy(workspace: workspace.path, writablePaths: [], network: .open, allowedHosts: [],
                                   readAccess: .everywhere, writeAccess: .everywhere)
        let shield = SandboxProfile.Guard(
            privateDirectories: [data.path],
            readableInside: [integration.path],
            unwritable: [integration.path],
            blockedSockets: [main],
            paneSocket: mine
        )
        let script = """
        cat '\(data.path)/remote/identity.key' >/dev/null 2>&1 && echo KEY-READ || echo key-blocked
        ls '\(data.path)' >/dev/null 2>&1 && echo DATA-LISTED || echo data-blocked
        echo x > '\(data.path)/state.json' 2>/dev/null && echo STATE-WRITTEN || echo state-blocked
        echo x > '\(integration.path)/x.sh' 2>/dev/null && echo INTEGRATION-WRITTEN || echo integration-write-blocked
        /bin/sh '\(integration.path)/x.sh'
        echo x > '\(workspace.path)/f' && echo workspace-ok
        /usr/bin/nc -U '\(main)' </dev/null 2>/dev/null | grep -q hi && echo MAIN-REACHED || echo main-blocked
        /usr/bin/nc -U '\(other)' </dev/null 2>/dev/null | grep -q hi && echo OTHER-REACHED || echo other-blocked
        /usr/bin/nc -U '\(mine)' </dev/null 2>/dev/null | grep -q hi && echo mine-ok || echo MINE-BLOCKED
        """
        let output = try runSandboxed(SandboxProfile.make(for: policy, guard: shield), script)
        for expected in ["key-blocked", "data-blocked", "state-blocked", "integration-write-blocked", "integration-ran",
                         "workspace-ok", "main-blocked", "other-blocked", "mine-ok"] {
            #expect(output.contains(expected), "\(expected) missing from:\n\(output)")
        }
    }

    // MARK: - The server

    /// Whatever comes through a pane socket acts for that pane only, and only through the
    /// `nems` tool's requests.
    @Test func paneSocketOnlyActsForItsSession() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appending(path: "d")
        let workspace = root.appending(path: "ws")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let mainSocket = data.appending(path: "server.sock").path
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let server = NemsServer(socketPath: mainSocket, privateDirectory: data, shell: "/bin/sh")
        try server.start()
        defer { server.stop() }
        let queue = DispatchQueue(label: "test.containment")

        // The app, on the main socket.
        let (app, appInbox) = try connect(mainSocket, queue: queue)
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        let id = UUID()
        let policy = SandboxPolicy(workspace: workspace.path, writablePaths: [], network: .off, allowedHosts: [])
        var spec = SessionSpec(id: id, workingDirectory: workspace.path, command: "echo \"SOCK=$NEMS_SOCKET=\"; sleep 30")
        spec.sandbox = policy
        app.send(ClientMessage.create(spec))
        #expect(waitUntil { appInbox.text(for: id).contains("SOCK=/") })
        let text = appInbox.text(for: id)
        let start = try #require(text.range(of: "SOCK="))
        let paneSocket = String(text[start.upperBound...].prefix { $0 != "=" })
        #expect(paneSocket.hasPrefix(data.appending(path: "panes").path))
        #expect(paneSocket != mainSocket)

        // As the pane (the test isn't sandboxed, but the pane socket is all a pane has).
        let (pane, paneInbox) = try connect(paneSocket, queue: queue)
        pane.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        let refused: [ClientMessage] = [
            .create(SessionSpec(id: UUID(), workingDirectory: workspace.path, command: "true")),
            .typeText(id: id, text: "x", submit: true),
            .setSandboxHosts(id: id, hosts: ["evil.example"]),
            .kill(id: id),
            .list,
            .remote(Data("{}".utf8)),
            .agentControlReply(requestID: UUID(), reply: AgentControlReply(output: "forged")),
        ]
        for message in refused { pane.send(message) }
        #expect(waitUntil { paneInbox.all.filter { if case .error(let e) = $0 { e.contains("sandboxed pane") } else { false } }.count == refused.count })
        #expect(server.sessionCount == 1)
        // Saying "Nems.app" didn't make it the app.
        #expect(queue.sync { server.appClient?.paneSession } == nil)

        // The tool's request reaches the app as this pane's, marked sandboxed.
        let requestID = UUID()
        pane.send(ClientMessage.agentControl(requestID: requestID, request: AgentControlRequest(caller: UUID(), action: .status(target: nil), sandboxed: false)))
        #expect(waitUntil { appInbox.agentControl(requestID) != nil })
        let forwarded = try #require(appInbox.agentControl(requestID))
        #expect(forwarded.caller == id)
        #expect(forwarded.sandboxed == true)

        // Browser: only web addresses its network reaches, rewritten to exactly what loads;
        // files are left to the tool.
        let open = UUID()
        pane.send(ClientMessage.agentControl(requestID: open, request: AgentControlRequest(caller: id, action: .browser(BrowserCommand(verb: .open(url: "localhost:3000"))))))
        #expect(waitUntil { appInbox.agentControl(open) != nil })
        if case .browser(let command)? = appInbox.agentControl(open)?.action {
            #expect(command.verb == .open(url: "http://localhost:3000"))
            #expect(command.deliversFiles == true)
        } else {
            Issue.record("open wasn't forwarded as a browser command")
        }
        for verb in [BrowserVerb.open(url: "file:///etc/hosts"), .open(url: "https://example.com"), .open(url: "some words to search"), .loadState(path: "/etc/hosts")] {
            let refusedID = UUID()
            pane.send(ClientMessage.agentControl(requestID: refusedID, request: AgentControlRequest(caller: id, action: .browser(BrowserCommand(verb: verb)))))
            #expect(waitUntil { paneInbox.reply(refusedID) != nil }, "\(verb)")
            #expect(paneInbox.reply(refusedID)?.exitCode == 1, "\(verb)")
            #expect(appInbox.agentControl(refusedID) == nil, "\(verb) reached the app")
        }

        // From the main socket, nobody can claim to be sandboxed (or not).
        let fromMain = UUID()
        app.send(ClientMessage.agentControl(requestID: fromMain, request: AgentControlRequest(caller: id, action: .list, sandboxed: true)))
        #expect(waitUntil { appInbox.agentControl(fromMain) != nil })
        #expect(appInbox.agentControl(fromMain)?.sandboxed == nil)

        // The socket goes with the session.
        app.send(ClientMessage.kill(id: id))
        #expect(waitUntil { !FileManager.default.fileExists(atPath: paneSocket) })
    }

    @Test func sandboxReachesOnlyItsNetwork() {
        func policy(_ network: SandboxPolicy.Network) -> SandboxPolicy {
            SandboxPolicy(workspace: "/w", writablePaths: [], network: network, allowedHosts: ["github.com"])
        }
        #expect(NemsServer.sandbox(policy(.off), reaches: "localhost"))
        #expect(NemsServer.sandbox(policy(.off), reaches: "[::1]"))
        #expect(!NemsServer.sandbox(policy(.off), reaches: "github.com"))
        #expect(NemsServer.sandbox(policy(.allowlist), reaches: "api.github.com"))
        #expect(!NemsServer.sandbox(policy(.allowlist), reaches: "duckduckgo.com"))
        #expect(!NemsServer.sandbox(policy(.allowlist), reaches: "printer.local"))
        #expect(NemsServer.sandbox(policy(.open), reaches: "duckduckgo.com"))
    }

    // MARK: - Helpers

    private func runSandboxed(_ profile: String, _ script: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", profile, "/bin/sh", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: output, as: UTF8.self)
    }

    private func connect(_ path: String, queue: DispatchQueue) throws -> (FrameConnection, ContainmentInbox) {
        let connection = FrameConnection(fd: try UnixSocket.connect(path: path), queue: queue)
        let inbox = ContainmentInbox()
        connection.onFrame = { inbox.receive($0) }
        connection.start()
        return (connection, inbox)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }
}

/// Answers "hi" to everyone who connects to `path`.
private final class Greeter: @unchecked Sendable {
    private let source: DispatchSourceRead

    init(path: String) throws {
        let fd = try UnixSocket.listen(path: path)
        source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler {
            while true {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                _ = "hi\n".withCString { write(client, $0, 3) }
                close(client)
            }
        }
        source.setCancelHandler { close(fd); unlink(path) }
        source.resume()
    }

    func stop() { source.cancel() }
}

private final class ContainmentInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [ServerMessage] = []
    private var output: [UUID: Data] = [:]

    func receive(_ frame: Frame) {
        lock.lock(); defer { lock.unlock() }
        switch frame {
        case .data(let id, let bytes): output[id, default: Data()].append(bytes)
        case .control: if let message = try? frame.decodeMessage(ServerMessage.self) { messages.append(message) }
        case .textLine: break
        }
    }

    func text(for id: UUID) -> String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: output[id] ?? Data(), as: UTF8.self)
    }

    var all: [ServerMessage] {
        lock.lock(); defer { lock.unlock() }
        return messages
    }

    /// The app's copy of a `nems` request.
    func agentControl(_ id: UUID) -> AgentControlRequest? {
        for case .agentControl(let requestID, let request) in all where requestID == id { return request }
        return nil
    }

    /// The tool's answer.
    func reply(_ id: UUID) -> AgentControlReply? {
        for case .agentControlReply(let requestID, let reply) in all where requestID == id { return reply }
        return nil
    }
}
