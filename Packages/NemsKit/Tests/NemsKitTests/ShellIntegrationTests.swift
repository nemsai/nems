import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite struct ShellEventTests {
    @Test func parsesPromptMarksAndReports() {
        #expect(ShellEvent.parse("133;A") == .promptStart)
        #expect(ShellEvent.parse("133;D;127") == .commandFinished(status: 127))
        #expect(ShellEvent.parse("133;D") == .commandFinished(status: nil))
        #expect(ShellEvent.parse("7502;caps;shell=zsh;suggest=1;search=0") == .capabilities(shell: "zsh", suggestions: true, historySearch: false))
        #expect(ShellEvent.parse("7502;buf;cur=3;text=git%3B%20x%25") == .buffer("git; x%", cursor: 3, isNewest: nil))
        #expect(ShellEvent.parse("7502;buf;cur=1;new=0;text=l") == .buffer("l", cursor: 1, isNewest: false))
        #expect(ShellEvent.parse("7502;cmd;cwd=%2Ftmp;text=ls%0A-la") == .command("ls\n-la", directory: "/tmp"))
        #expect(ShellEvent.parse("7502;nope") == nil)
    }

    @Test func scannerFindsSeveralKindsAcrossChunks() {
        var scanner = OSCScanner(prefixes: ["7501;", "133;", "7502;"])
        let first = scanner.scan(Data("a\u{1b}]133;A\u{07}b\u{1b}]0;title\u{07}\u{1b}]7502;buf;cur=1;te".utf8))
        let second = scanner.scan(Data("xt=l\u{1b}\\\u{1b}]1337;x\u{07}".utf8))
        #expect(first == ["133;A"])
        #expect(second == ["7502;buf;cur=1;text=l"])
    }
}

private final class ShellInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [ServerMessage] = []
    func receive(_ frame: Frame) {
        guard case .control = frame, let message = try? frame.decodeMessage(ServerMessage.self) else { return }
        lock.withLock { messages.append(message) }
    }
    var all: [ServerMessage] { lock.withLock { messages } }
    var states: [ShellPromptState] { all.compactMap { if case .shellState(_, let s) = $0 { s } else { nil } } }
    var commands: [ShellCommand] { all.compactMap { if case .shellCommand(_, let c) = $0 { c } else { nil } } }
}

private func eventually(timeout: TimeInterval = 8, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(20_000)
    }
    return condition()
}

@Suite(.serialized) struct ShellIntegrationServerTests {
    /// Runs `shell` interactively with the integration, in a HOME of its own.
    private func run(shell: String, rc: (name: String, contents: String)? = nil, _ body: (FrameConnection, UUID, ShellInbox) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "nems-shell-\(UUID().uuidString)")
        let home = root.appending(path: "home")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        if let rc { try Data(rc.contents.utf8).write(to: home.appending(path: rc.name)) }
        defer { try? FileManager.default.removeItem(at: root) }

        let path = root.appending(path: "s.sock").path
        let server = NemsServer(socketPath: path, shellIntegrationDirectory: root.appending(path: "integration"), shell: shell)
        try server.start()
        defer { server.stop() }

        let connection = FrameConnection(fd: try UnixSocket.connect(path: path), queue: DispatchQueue(label: "test.shell"))
        let inbox = ShellInbox()
        connection.onFrame = { inbox.receive($0) }
        connection.start()
        defer { connection.close() }
        let id = UUID()
        connection.send(ClientMessage.create(SessionSpec(
            id: id,
            workingDirectory: home.path,
            environment: ["HOME": home.path, "ZDOTDIR": home.path, "HISTFILE": home.appending(path: ".hist").path]
        )))
        try body(connection, id, inbox)
        connection.send(ClientMessage.kill(id: id))
    }

    private func type(_ text: String, into id: UUID, on connection: FrameConnection) {
        connection.send(Frame.data(session: id, bytes: Data(text.utf8)))
    }

    @Test func zshReportsPromptBufferAndCommands() throws {
        try run(shell: "/bin/zsh", rc: (".zshrc", "PS1='%% '\n")) { connection, id, inbox in
            #expect(eventually { inbox.states.last?.isAtPrompt == true })
            #expect(inbox.states.last?.shell == "zsh")
            #expect(inbox.states.last?.hasOwnSuggestions == false)
            #expect(inbox.states.last?.hasOwnHistorySearch == false)

            type("echo n", into: id, on: connection)
            #expect(eventually { inbox.states.last?.buffer == "echo n" && inbox.states.last?.cursor == 6 })
            #expect(inbox.states.last?.isOnNewestHistoryLine == true)
            type("ems\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command == "echo nems" && $0.exitStatus == 0 } })
            #expect(inbox.commands.first?.directory?.hasSuffix("/home") == true)

            type("false\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command == "false" && $0.exitStatus == 1 } })
            #expect(eventually { inbox.states.last?.isAtPrompt == true })

            // ↑ recalls the last command: no longer on the newest line.
            type("\u{1b}[A", into: id, on: connection)
            #expect(eventually { inbox.states.last?.buffer == "false" && inbox.states.last?.isOnNewestHistoryLine == false })
        }
    }

    @Test func zshNoticesUserHistorySearch() throws {
        try run(shell: "/bin/zsh", rc: (".zshrc", "my-search() { :; }\nzle -N my-search\nbindkey '^R' my-search\n")) { _, _, inbox in
            #expect(eventually { inbox.states.last?.hasOwnHistorySearch == true })
        }
    }

    /// The user's startup files put their own folder first; Nems' commands still win.
    @Test func zshKeepsNemsBinFirstOnPath() throws {
        try run(shell: "/bin/zsh", rc: (".zshrc", "PS1='%% '\nPATH=\"/opt/elsewhere:$PATH\"\n")) { connection, id, inbox in
            #expect(eventually { inbox.states.last?.isAtPrompt == true })
            type("[ \"${PATH%%:*}\" = \"$NEMS_BIN\" ] && [ \"$(print -l $path | grep -cxF \"$NEMS_BIN\")\" = 1 ]\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command.hasPrefix("[ ") && $0.exitStatus == 0 } })
            #expect(!inbox.commands.contains { $0.command.hasPrefix("[ ") && $0.exitStatus != 0 })
        }
    }

    @Test func bashKeepsNemsBinFirstOnPath() throws {
        try run(shell: "/bin/bash", rc: (".bash_profile", "PS1='$ '\nset -o history\n")) { connection, id, inbox in
            #expect(eventually { inbox.states.last?.isAtPrompt == true })
            // Moved after the integration ran, as a tool like nvm would: fixed by the next prompt.
            type("PATH=\"/opt/elsewhere:$PATH\"\r", into: id, on: connection)
            type("[ \"${PATH%%:*}\" = \"$NEMS_BIN\" ] && [ \"$(tr : '\\n' <<< \"$PATH\" | grep -cxF \"$NEMS_BIN\")\" = 1 ]\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command.hasPrefix("[ ") && $0.exitStatus == 0 } })
            #expect(!inbox.commands.contains { $0.command.hasPrefix("[ ") && $0.exitStatus != 0 })
        }
    }

    @Test func bashReportsPromptAndCommands() throws {
        // Like a real setup: .bash_profile loads .bashrc, which sets the prompt.
        try run(shell: "/bin/bash", rc: (".bash_profile", "PS1='$ '\nset -o history\n")) { connection, id, inbox in
            #expect(eventually { inbox.states.last?.isAtPrompt == true })
            #expect(inbox.states.last?.shell == "bash")
            type("echo one; echo two\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command == "echo one; echo two" && $0.exitStatus == 0 } })
            type("sh -c 'exit 3'\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command == "sh -c 'exit 3'" && $0.exitStatus == 3 } })
            // Left out of history by the user's settings: not reported either.
            type("HISTCONTROL=ignorespace\r", into: id, on: connection)
            type(" echo secret\r", into: id, on: connection)
            type("echo after\r", into: id, on: connection)
            #expect(eventually { inbox.commands.contains { $0.command == "echo after" } })
            #expect(!inbox.commands.contains { $0.command.contains("secret") })
        }
    }
}
