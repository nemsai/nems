import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite struct ScrollbackTextTests {
    @Test func keepsWhatWasOnScreen() {
        let output = "\u{1b}[1m%\u{1b}[0m      \r \r\u{1b}]133;A\u{07}\r\u{1b}[J~ % ls\r\nREADME.md  src\r\n"
            + "progress 10%\rprogress 100%\r\n"
            + "\u{1b}[?1049hfull screen app\u{1b}[?1049l"
            + "tab\there\r\n~ % "
        #expect(ScrollbackText.lines(from: Data(output.utf8)) == [
            "~ % ls", "README.md  src", "progress 100%", "tab     here", "~ %",
        ])
    }

    @Test func keepsOnlyTheLastLines() {
        let output = (1...20).map { "line \($0)" }.joined(separator: "\n")
        #expect(ScrollbackText.lines(from: Data(output.utf8), limit: 3) == ["line 18", "line 19", "line 20"])
    }
}

private final class RestoreInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var output = Data()
    private var messages: [ServerMessage] = []
    func receive(_ frame: Frame) {
        lock.withLock {
            switch frame {
            case .data(_, let bytes): output.append(bytes)
            case .control: if let message = try? frame.decodeMessage(ServerMessage.self) { messages.append(message) }
            case .textLine: break
            }
        }
    }
    var text: String { lock.withLock { String(decoding: output, as: UTF8.self) } }
    var states: [ShellPromptState] { lock.withLock { messages.compactMap { if case .shellState(_, let s) = $0 { s } else { nil } } } }
    var attachedInfo: SessionInfo? { lock.withLock { messages.compactMap { if case .attached(let i) = $0 { i } else { nil } }.last } }
    var lastStatus: SessionInfo? { lock.withLock { messages.compactMap { if case .status(let i) = $0 { i } else { nil } }.last } }
}

private func waitFor(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

@Suite(.serialized) struct SessionRestoreServerTests {
    @Test func scrollbackComesBackAfterTheServerRestarts() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "nems-restore-\(UUID().uuidString)")
        let home = root.appending(path: "home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data("PS1='%% '\n".utf8).write(to: home.appending(path: ".zshrc"))
        defer { try? FileManager.default.removeItem(at: root) }
        let scrollback = root.appending(path: "scrollback")
        let id = UUID()
        let spec = SessionSpec(id: id, workingDirectory: home.path, environment: ["HOME": home.path, "ZDOTDIR": home.path], columns: 60, rows: 20)

        func start(_ socket: String) throws -> (NemsServer, FrameConnection, RestoreInbox) {
            // Unix socket paths are short; keep this one in /tmp.
            let socketPath = "/tmp/nems-r-\(getpid())-\(socket)"
            let server = NemsServer(socketPath: socketPath, shellIntegrationDirectory: root.appending(path: "integration"), scrollbackDirectory: scrollback, shell: "/bin/zsh")
            try server.start()
            let connection = FrameConnection(fd: try UnixSocket.connect(path: socketPath), queue: DispatchQueue(label: "test.restore.\(socket)"))
            let inbox = RestoreInbox()
            connection.onFrame = { inbox.receive($0) }
            connection.start()
            connection.send(ClientMessage.create(spec))
            return (server, connection, inbox)
        }

        // First life: run a long command; the shell state names it while it runs.
        let (first, firstConnection, firstInbox) = try start("a.sock")
        #expect(waitFor { firstInbox.states.last?.isAtPrompt == true })
        firstConnection.send(Frame.data(session: id, bytes: Data("echo before-reboot; sleep 30\r".utf8)))
        #expect(waitFor { firstInbox.states.last?.runningCommand?.command == "echo before-reboot; sleep 30" })
        #expect(waitFor { firstInbox.text.contains("before-reboot\r\n") })
        first.stop()
        firstConnection.close()
        #expect(FileManager.default.fileExists(atPath: scrollback.appending(path: "\(id.uuidString).txt").path))

        // Second life (after a reboot): the old output waits until asked for.
        let (second, secondConnection, secondInbox) = try start("b.sock")
        defer { second.stop() }
        #expect(waitFor { secondInbox.states.last?.isAtPrompt == true })
        #expect(secondInbox.states.last?.runningCommand == nil)
        #expect(secondInbox.attachedInfo?.previousOutputSavedAt != nil)
        usleep(300_000)
        #expect(!secondInbox.text.contains("before-reboot"))

        // Asked for: it shows dimmed above a "Restored" divider, and is then used up.
        secondConnection.send(ClientMessage.showPreviousOutput(id: id))
        #expect(waitFor { secondInbox.text.contains("Restored · previous output from") })
        #expect(secondInbox.text.contains("\u{1b}[2mbefore-reboot\u{1b}[0m"))
        #expect(waitFor { secondInbox.lastStatus?.previousOutputSavedAt == nil && secondInbox.lastStatus != nil })
        #expect(!FileManager.default.fileExists(atPath: scrollback.appending(path: "\(id.uuidString).previous.txt").path))

        // Closing the pane forgets its scrollback.
        secondConnection.send(ClientMessage.kill(id: id))
        #expect(waitFor { !FileManager.default.fileExists(atPath: scrollback.appending(path: "\(id.uuidString).txt").path) })
        secondConnection.close()
    }
}
