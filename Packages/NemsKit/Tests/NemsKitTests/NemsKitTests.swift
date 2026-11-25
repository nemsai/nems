import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite struct FrameTests {
    @Test func controlAndDataFramesRoundTrip() throws {
        let id = UUID()
        let frames: [Frame] = [
            .message(ClientMessage.attach(id: id, columns: 120, rows: 40)),
            .data(session: id, bytes: Data("hello\u{1b}[0m".utf8)),
            .data(session: id, bytes: Data()),
        ]
        var decoder = FrameDecoder()
        // Feed the stream one byte at a time to exercise partial frames.
        for byte in frames.map({ $0.encoded() }).reduce(Data(), +) {
            decoder.append(Data([byte]))
        }
        var decoded: [Frame] = []
        while let frame = try decoder.next() { decoded.append(frame) }
        #expect(decoded == frames)
        #expect(try decoded[0].decodeMessage(ClientMessage.self) == .attach(id: id, columns: 120, rows: 40))
    }

    @Test func rejectsOversizedFrames() {
        var decoder = FrameDecoder()
        decoder.append(Data([0x10, 0xFF, 0xFF, 0xFF, 0]))
        #expect(throws: FrameError.self) { try decoder.next() }
    }

    @Test func textLinesDecodeAlongsideFrames() throws {
        var decoder = FrameDecoder()
        decoder.append(Data("nems-status abc state=done\n".utf8))
        #expect(try decoder.next() == .textLine("nems-status abc state=done"))
        #expect(try decoder.next() == nil)
    }

    /// `nems hook` sends a hello and an event and hangs up before the hello's answer is
    /// written: the event, already sent, still arrives.
    @Test func framesSentBeforeHangingUpArriveThoughTheAnswerCannotBeWritten() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let peer = fds[1]
        UnixSocket.setNoSigPipe(peer)
        @Sendable func write(_ frame: Frame) {
            let bytes = frame.encoded()
            _ = bytes.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) }
        }
        let connection = FrameConnection(fd: fds[0], queue: DispatchQueue(label: "test.hangup"))
        let id = UUID()
        let log = HangUpLog()
        connection.onFrame = { frame in
            guard let message = try? frame.decodeMessage(ClientMessage.self) else { return }
            log.add(message)
            guard case .hello = message else { return }
            // The event goes out and the client hangs up while the hello is handled, so
            // the answer finds nobody to write to.
            write(.message(ClientMessage.agentHook(id: id, event: .clear(tool: nil))))
            Darwin.close(peer)
            connection.send(ServerMessage.hello(protocolVersion: nemsProtocolVersion, serverPID: 1))
        }
        connection.onClose = { log.close() }
        connection.start()
        write(.message(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "nems-hook")))
        #expect(waitUntil { log.isClosed })
        #expect(log.messages == [
            .hello(protocolVersion: nemsProtocolVersion, client: "nems-hook"),
            .agentHook(id: id, event: .clear(tool: nil)),
        ])
    }
}

private final class HangUpLog: @unchecked Sendable {
    private let lock = NSLock()
    private var received: [ClientMessage] = []
    private var closed = false
    func add(_ message: ClientMessage) { lock.withLock { received.append(message) } }
    func close() { lock.withLock { closed = true } }
    var messages: [ClientMessage] { lock.withLock { received } }
    var isClosed: Bool { lock.withLock { closed } }
}

@Suite struct OSC7501Tests {
    @Test func parsesSpecExamples() {
        // From the spec: msg is base64 of "Installing updates", "Password required…".
        #expect(OSC7501.parse("state=working:app=brew:msg=SW5zdGFsbGluZyB1cGRhdGVz")
            == .set(ProgramStatusRecord(state: .working, app: "brew", message: "Installing updates")))
        #expect(OSC7501.parse("state=blocked:kind=auth:app=brew:msg=UGFzc3dvcmQgcmVxdWlyZWQgdG8gaW5zdGFsbCB1cGRhdGVz")
            == .set(ProgramStatusRecord(state: .blocked, app: "brew", kind: .auth, message: "Password required to install updates")))
        #expect(OSC7501.parse("state=working:id=us-east:progress=40:msg=UHVzaGluZyBpbWFnZQ")
            == .set(ProgramStatusRecord(id: "us-east", state: .working, message: "Pushing image", progress: 40)))
        #expect(OSC7501.parse("state=clear:id=us-east") == .clear(id: "us-east"))
        #expect(OSC7501.parse("state=clear") == .clear(id: nil))
        #expect(OSC7501.parse("?") == .query)
    }

    @Test func followsParsingRules() {
        // Whitespace trimmed, last value wins, unknown keys and malformed pairs skipped.
        #expect(OSC7501.parse(" state = idle : state=done : future=1 : nope : =x ") == .set(ProgramStatusRecord(state: .done)))
        // kind only applies to blocked; progress only to working/blocked.
        #expect(OSC7501.parse("state=done:kind=permission:progress=50") == .set(ProgramStatusRecord(state: .done)))
        // Missing or unknown state rejects the report; so does a limit violation.
        #expect(OSC7501.parse("app=x") == nil)
        #expect(OSC7501.parse("state=bogus") == nil)
        #expect(OSC7501.parse("state=idle:app=\(String(repeating: "a", count: 33))") == nil)
    }

    @Test func parsesStatusLines() {
        let id = UUID()
        let parsed = OSC7501.parseStatusLine("nems-status \(id.uuidString) state=blocked:kind=permission:app=codex")
        #expect(parsed?.session == id)
        #expect(parsed?.report == .set(ProgramStatusRecord(state: .blocked, app: "codex", kind: .permission)))
        #expect(OSC7501.parseStatusLine("hello") == nil)
    }

    @Test func removesAnsweredQueries() {
        let data = Data("a\u{1b}]7501;?\u{1b}\\b\u{1b}]7501;?\u{07}c\u{1b}[c".utf8)
        #expect(OSC7501.removingQueries(from: data) == Data("abc\u{1b}[c".utf8))
    }

    @Test func scannerFindsSequencesAcrossChunksAndTerminators() {
        var scanner = OSC7501Scanner()
        let stream = "before\u{1b}]0;title\u{07}text\u{1b}]7501;state=working:app=a\u{07}mid\u{1b}[31mred\u{1b}]7501;?\u{1b}\\end"
        var payloads: [String] = []
        // Feed in 3-byte chunks so sequences are split.
        let bytes = Array(stream.utf8)
        for start in stride(from: 0, to: bytes.count, by: 3) {
            payloads += scanner.scan(Data(bytes[start..<min(start + 3, bytes.count)]))
        }
        #expect(payloads == ["state=working:app=a", "?"])
    }

    @Test func scannerIgnoresOtherOSCs() {
        var scanner = OSC7501Scanner()
        #expect(scanner.scan(Data("\u{1b}]750;x\u{07}\u{1b}]75011;y\u{07}\u{1b}]8;;http://a\u{1b}\\".utf8)) == [])
    }
}

@Suite struct ReplayBufferTests {
    @Test func trimsAtLineBoundary() {
        var buffer = ReplayBuffer(capacity: 100)
        for index in 0..<50 {
            buffer.append(Data("line \(index)\n".utf8))
        }
        #expect(buffer.bytes.count <= 100)
        #expect(buffer.bytes.first != nil)
        let text = String(decoding: buffer.bytes, as: UTF8.self)
        #expect(text.hasPrefix("line "))
        #expect(text.hasSuffix("line 49\n"))
    }

    @Test func tracksAlternateScreen() {
        var buffer = ReplayBuffer(capacity: 1024)
        buffer.append(Data("\u{1b}[?1049hvim".utf8))
        #expect(buffer.isAlternateScreen)
        buffer.append(Data("bye\u{1b}[?1049l".utf8))
        #expect(!buffer.isAlternateScreen)
    }

    /// Claude Code switches to the alternate screen and mouse reporting once, then redraws
    /// for hours: a client attaching after those bytes are trimmed still gets the modes.
    @Test func keepsModesFromTrimmedOutput() {
        var buffer = ReplayBuffer(capacity: 200)
        buffer.append(Data("\u{1b}[?1049h\u{1b}[?1000;1006h\u{1b}[?2004h\u{1b}[?2026h\u{1b}[?1004h\u{1b}[?1004l\n".utf8))
        for index in 0..<40 {
            buffer.append(Data("frame \(index)\n".utf8))
        }
        let kept = String(decoding: buffer.bytes, as: UTF8.self)
        #expect(!kept.contains("\u{1b}[?1049h"))
        let screen = String(decoding: buffer.screen, as: UTF8.self)
        #expect(screen == "\u{1b}[?1000h\u{1b}[?1004l\u{1b}[?1006h\u{1b}[?1049h\u{1b}[?2004h" + kept)
    }

    @Test func aFullResetForgetsTrimmedModes() {
        var buffer = ReplayBuffer(capacity: 200)
        buffer.append(Data("\u{1b}[?1049h\u{1b}c\n".utf8))
        for index in 0..<40 {
            buffer.append(Data("frame \(index)\n".utf8))
        }
        #expect(buffer.screen == buffer.bytes)
    }

    @Test func nothingTrimmedMeansNothingAdded() {
        var buffer = ReplayBuffer(capacity: 1024)
        buffer.append(Data("\u{1b}[?1049h\u{1b}[?1000h".utf8))
        #expect(buffer.screen == buffer.bytes)
    }

    @Test func aShortReplayUnderTheLimitIsTheWholeScreen() {
        var buffer = ReplayBuffer(capacity: 1024)
        buffer.append(Data("\u{1b}[?1049hhello\n".utf8))
        #expect(buffer.screen(limit: 512) == buffer.screen)
    }

    /// A phone gets the end, from a line, with the modes the start set.
    @Test func aLimitedReplayStartsAtALineWithTheModesBefore() {
        var buffer = ReplayBuffer(capacity: 4096)
        buffer.append(Data("\u{1b}[?1049h\u{1b}[?2004h\n".utf8))
        for index in 0..<100 {
            buffer.append(Data("line \(index)\n".utf8))
        }
        let replay = String(decoding: buffer.screen(limit: 200), as: UTF8.self)
        let preamble = "\u{1b}[?1049h\u{1b}[?2004h"
        #expect(replay.hasPrefix(preamble + "line "))
        #expect(replay.hasSuffix("line 99\n"))
        #expect(replay.utf8.count <= preamble.utf8.count + 200)
    }

    /// A full-screen agent's redraws: the replay starts at a whole one.
    @Test func aLimitedReplayStartsAtAFrame() {
        var buffer = ReplayBuffer(capacity: 8192)
        buffer.append(Data("\u{1b}[?1049h".utf8))
        for index in 0..<100 {
            buffer.append(Data("\u{1b}[?2026h\u{1b}[H frame \(index) \u{1b}[?2026l".utf8))
        }
        let replay = String(decoding: buffer.screen(limit: 300), as: UTF8.self)
        #expect(replay.hasPrefix("\u{1b}[?1049h\u{1b}[?2026h\u{1b}[H frame "))
        #expect(replay.hasSuffix("frame 99 \u{1b}[?2026l"))
    }
}

/// Collects what a test client receives.
private final class Inbox: @unchecked Sendable {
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
}

private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

@Suite(.serialized) struct ServerTests {
    private func connect(_ path: String, queue: DispatchQueue) throws -> (FrameConnection, Inbox) {
        let connection = FrameConnection(fd: try UnixSocket.connect(path: path), queue: queue)
        let inbox = Inbox()
        connection.onFrame = { inbox.receive($0) }
        connection.start()
        return (connection, inbox)
    }

    /// The app keeps the conversation the hooks named with its pane, to resume exactly
    /// that one after a restart.
    @Test func theAppHearsWhichAgentSessionAPaneRuns() throws {
        let path = NSTemporaryDirectory() + "nems-test-\(getpid())-transcript.sock"
        let server = NemsServer(socketPath: path)
        try server.start()
        defer { server.stop() }
        let id = UUID()
        let (app, inbox) = try connect(path, queue: DispatchQueue(label: "test.app"))
        app.send(ClientMessage.create(SessionSpec(id: id, workingDirectory: NSTemporaryDirectory(), command: "sleep 30")))
        #expect(waitUntil { inbox.all.contains { if case .attached = $0 { true } else { false } } })
        let (hook, _) = try connect(path, queue: DispatchQueue(label: "test.hook"))
        hook.send(ClientMessage.agentHook(id: id, event: .transcript(path: "/tmp/projects/abc.jsonl")))
        #expect(waitUntil {
            inbox.all.contains { if case .status(let info) = $0 { info.id == id && info.agentSession == "/tmp/projects/abc.jsonl" } else { false } }
        })
        app.send(ClientMessage.kill(id: id))
    }

    @Test func sessionsSurviveClientDisconnectAndReplayOutput() throws {
        let path = NSTemporaryDirectory() + "nems-test-\(getpid()).sock"
        let server = NemsServer(socketPath: path)
        try server.start()
        defer { server.stop() }
        let queue = DispatchQueue(label: "test.client")

        let id = UUID()
        let (first, firstInbox) = try connect(path, queue: queue)
        first.send(ClientMessage.create(SessionSpec(
            id: id,
            workingDirectory: NSTemporaryDirectory(),
            command: "echo nems-ready; pwd; sleep 30"
        )))
        #expect(waitUntil { firstInbox.text(for: id).contains("nems-ready") })
        first.close()

        // A new client (the reopened app) attaches and sees the earlier output replayed.
        let (second, secondInbox) = try connect(path, queue: queue)
        second.send(ClientMessage.attach(id: id, columns: 100, rows: 30))
        #expect(waitUntil { secondInbox.text(for: id).contains("nems-ready") })
        #expect(secondInbox.all.contains { if case .attached(let info) = $0 { info.id == id && info.isRunning } else { false } })

        // Typed input reaches the process; killing removes the session.
        second.send(ClientMessage.kill(id: id))
        #expect(waitUntil { server.sessionCount == 0 })

        second.send(ClientMessage.attach(id: id, columns: 80, rows: 24))
        #expect(waitUntil { secondInbox.all.contains(.notFound(id: id)) })
        second.close()
    }

    @Test func agentStatusFromOSCAndStatusLine() throws {
        // As in `NemsServerMain`: a hook client hanging up must not kill the server.
        signal(SIGPIPE, SIG_IGN)
        let path = NSTemporaryDirectory() + "nems-test3-\(getpid()).sock"
        let server = NemsServer(socketPath: path)
        try server.start()
        defer { server.stop() }

        let id = UUID()
        let (client, inbox) = try connect(path, queue: DispatchQueue(label: "test.client3"))
        // Like Claude Code: probe for support, read the answer, then report.
        let script = [
            "stty raw -echo",
            "printf '\\033]7501;?\\033\\\\'",
            "dd bs=1 count=9 2>/dev/null | od -An -c | tr -s ' '",
            "stty sane",
            "printf '\\033]7501;state=working:app=claude-code:title=Rml4IGF1dGg\\007'",
            "sleep 30",
        ].joined(separator: "; ")
        client.send(ClientMessage.create(SessionSpec(id: id, workingDirectory: NSHomeDirectory(), command: script)))
        // The server answered the probe itself (the program read it back)…
        #expect(waitUntil { inbox.text(for: id).contains("7 5 0 1 ; ?") })
        // …and kept the probe away from the emulator, which would answer a second time.
        #expect(!inbox.text(for: id).contains("\u{1b}]7501;?"))
        #expect(waitUntil { inbox.all.contains { if case .agentStatus(id, let s?) = $0 { s.state == .working && s.agent == "Claude Code" && s.title == "Fix auth" } else { false } } })

        // A child record that is blocked outranks the working root, and inherits its app.
        let fd = try UnixSocket.connect(path: path)
        let line = "nems-status \(id.uuidString) state=blocked:id=worker:kind=permission:msg=QXBwcm92ZT8\n"
        _ = line.withCString { write(fd, $0, strlen($0)) }
        close(fd)
        #expect(waitUntil { inbox.all.contains { if case .agentStatus(id, let s?) = $0 { s.state == .blocked && s.kind == .permission && s.agent == "Claude Code" && s.message == "Approve?" && s.title == "Fix auth" } else { false } } })

        // When the reporting program is still in the foreground, the status stays.
        usleep(1_500_000)
        #expect(!inbox.all.contains(.agentStatus(id: id, status: nil)))
        client.send(ClientMessage.kill(id: id))
        client.close()
    }

    @Test func screenStatusReachesPhonesAndYieldsToOSC() throws {
        signal(SIGPIPE, SIG_IGN)
        let path = NSTemporaryDirectory() + "nems-test4-\(getpid()).sock"
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-screen-test-\(UUID().uuidString)")
        let server = NemsServer(socketPath: path, remoteDirectory: base)
        try server.start()
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: base)
        }

        let id = UUID()
        let (client, inbox) = try connect(path, queue: DispatchQueue(label: "test.client4"))
        client.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        client.send(ClientMessage.create(SessionSpec(id: id, workingDirectory: NSHomeDirectory(), command: "sleep 30")))
        #expect(waitUntil { inbox.all.contains { if case .attached(let info) = $0 { info.id == id } else { false } } })

        func remoteAgent() -> AgentStatus? {
            server.queue.sync { server.sessions[id].flatMap { server.remote?.terminalInfo($0).agent } }
        }

        // Codex reports nothing; the app reads its screen and tells the server.
        let screen = AgentStatus(agent: "Codex", app: "codex", state: .working)
        client.send(ClientMessage.screenAgentStatus(id: id, status: screen))
        #expect(waitUntil { remoteAgent()?.agent == "Codex" && remoteAgent()?.state == .working })
        #expect(server.queue.sync { server.sessions[id]?.remoteAgent?.state } == .working)
        // The app is not sent its own status back as if the agent had reported it.
        #expect(!inbox.all.contains { if case .agentStatus(id, _?) = $0 { true } else { false } })

        // An OSC 7501 report wins over the screen…
        func statusLine(_ body: String) throws {
            let fd = try UnixSocket.connect(path: path)
            let line = "nems-status \(id.uuidString) \(body)\n"
            _ = line.withCString { write(fd, $0, strlen($0)) }
            close(fd)
        }
        try statusLine("state=blocked:kind=permission:app=claude-code")
        #expect(waitUntil { remoteAgent()?.state == .blocked && remoteAgent()?.agent == "Claude Code" })
        #expect(waitUntil { inbox.all.contains { if case .agentStatus(id, let s?) = $0 { s.state == .blocked } else { false } } })

        // …and once it clears, the screen status shows again.
        try statusLine("state=clear")
        #expect(waitUntil { remoteAgent()?.agent == "Codex" && remoteAgent()?.state == .working })

        // The app saw the agent stop.
        client.send(ClientMessage.screenAgentStatus(id: id, status: nil))
        #expect(waitUntil { remoteAgent() == nil })
        client.send(ClientMessage.kill(id: id))
        client.close()
    }

    @Test func interactiveInputAndExit() throws {
        let path = NSTemporaryDirectory() + "nems-test2-\(getpid()).sock"
        let server = NemsServer(socketPath: path)
        try server.start()
        defer { server.stop() }

        let id = UUID()
        let (client, inbox) = try connect(path, queue: DispatchQueue(label: "test.client2"))
        client.send(ClientMessage.create(SessionSpec(id: id, workingDirectory: NSHomeDirectory(), command: "read line; echo got:$line")))
        usleep(300_000)
        client.send(Frame.data(session: id, bytes: Data("abc\r".utf8)))
        #expect(waitUntil { inbox.text(for: id).contains("got:abc") })
        #expect(waitUntil { inbox.all.contains(.exited(id: id, status: 0)) })
        client.close()
    }
}
