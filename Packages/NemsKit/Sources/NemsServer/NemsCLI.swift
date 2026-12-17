import Foundation
import Darwin
import NemsProtocol

/// `nems`: the command-line tool agents use to start and talk to other agents
/// (`Nems --cli …`, put on every session's PATH by the server).
///
///     nems run [--fg] [--in <folder>] <agent> "<task>"   start a helper in a pane next to yours
///     nems send <tab> "<message>"                        type a message into another agent
///     nems status [<tab>] [--json]                       state of a pane, or of your helpers
///     nems read <tab> [--lines <n>]                      what is on its screen
///     nems wait <tab> [--timeout <seconds>]              wait for a helper to finish
///     nems list [--json]                                 every agent
///     nems report "<text>"                               a helper's report for whoever started it
public enum NemsCLIMain {
    public static func run(_ arguments: [String]) -> Never {
        var arguments = arguments
        let json = arguments.contains("--json")
        arguments.removeAll { $0 == "--json" }
        // Run by an agent's hooks, not by people: never fails, never prints.
        if arguments.first == "hook" { hook(Array(arguments.dropFirst())) }
        // Run by the server and by Claude Code for scheduled tasks, not by people.
        if arguments.first == "scheduled-run" { ScheduledRunCLI.run() }
        if arguments.first == "approvals" { ScheduledApprovalsMCP.run() }
        guard let command = arguments.first, !["help", "-h", "--help"].contains(command) else {
            print(usage)
            exit(arguments.isEmpty ? 2 : 0)
        }
        let rest = Array(arguments.dropFirst())
        do {
            switch command {
            case "run": try runHelper(rest, json: json)
            case "send":
                guard rest.count >= 2 else { throw UsageError("nems send <tab> \"<message>\"") }
                finish(try request(.send(target: rest[0], message: try text(rest.dropFirst()))))
            case "status":
                finish(try request(.status(target: rest.first), json: json))
            case "read":
                guard let target = rest.first else { throw UsageError("nems read <tab> [--lines <n>]") }
                let lines = try option("--lines", in: rest).map { value in
                    guard let lines = Int(value), lines > 0 else { throw UsageError("--lines takes a number") }
                    return lines
                } ?? 40
                finish(try request(.read(target: target, lines: lines)))
            case "wait": try wait(rest, json: json)
            case "list": finish(try request(.list, json: json))
            case "browser": try browser(rest, json: json)
            case "sim", "simulator": try simulator(rest, json: json)
            case "mcp": NemsMCPServer.run()
            case "task", "tasks": try TasksCLI.run(rest, json: json)
            case "report":
                guard !rest.isEmpty else { throw UsageError("nems report \"<text>\"") }
                finish(try request(.report(text: try text(rest[...]))))
            default:
                throw UsageError("unknown command “\(command)”. Run `nems help` for the commands.")
            }
        } catch let error as UsageError {
            fail("nems: \(error.message)", code: 2)
        } catch let error as TaskError {
            if json {
                FileHandle.standardError.write(Data((TasksJSON.string(TasksJSON.error(error)) + "\n").utf8))
                exit(1)
            }
            fail("nems: \(error.message)")
        } catch {
            fail("nems: \(error)")
        }
        exit(0)
    }

    static let usage = """
    nems — start and talk to other agents in Nems.

      nems run [--fg] [--in <folder>] <agent> "<task>"
          Start <agent> (claude, codex, gemini, …) on <task> in a new pane next to
          yours, without taking focus unless --fg. Prints the helper's handle.
          When the helper finishes, its report is typed into your input.
      nems send <tab> "<message>"      Type a message into another agent and submit it.
      nems status [<tab>] [--json]     State of a tab, or of the helpers you started.
      nems read <tab> [--lines <n>]    The last lines on its screen (default 40).
      nems wait <tab> [--timeout <s>]  Wait until a helper finishes; prints its report.
      nems list [--json]               Every agent, with its handle.
      nems report "<text>"             As a helper: send your report to the agent that
                                       started you. Do this once, when you are done.
      nems browser <command>           Drive the browser pane of your tab (open, snapshot,
                                       click, type…). `nems browser help` lists them.
      nems sim <command>               The iOS Simulator pane of your tab (open, device,
                                       list). `nems sim help` says how to tap in it.
      nems task <command>              Projects and tasks (list, show, next, add, set,
                                       link, comment…). `nems task help` lists them.
      nems mcp                         The browser and task tools as an MCP server (stdio).

    <tab> is a handle from `nems list` or `nems run`, or a tab's title. Use - as the
    text to read it from standard input.
    """

    // MARK: - Commands

    private static func runHelper(_ arguments: [String], json: Bool) throws {
        var arguments = arguments
        var foreground = false
        var directory: String?
        while let first = arguments.first, first.hasPrefix("--") {
            arguments.removeFirst()
            switch first {
            case "--bg": foreground = false
            case "--fg": foreground = true
            case "--in":
                guard !arguments.isEmpty else { throw UsageError("--in takes a folder") }
                directory = URL(fileURLWithPath: arguments.removeFirst()).standardizedFileURL.path
            default: throw UsageError("unknown option \(first) for `nems run`")
            }
        }
        guard arguments.count >= 2 else { throw UsageError("nems run [--fg] [--in <folder>] <agent> \"<task>\"") }
        let task = try text(arguments.dropFirst())
        finish(try request(.run(agent: arguments[0], task: task, foreground: foreground, directory: directory ?? FileManager.default.currentDirectoryPath), json: json))
    }

    /// Asks for the helper's status every second until it reported or finished.
    private static func wait(_ arguments: [String], json: Bool) throws {
        guard let target = arguments.first else { throw UsageError("nems wait <tab> [--timeout <seconds>]") }
        let timeout = try option("--timeout", in: arguments).map { value in
            guard let seconds = TimeInterval(value), seconds > 0 else { throw UsageError("--timeout takes a number of seconds") }
            return seconds
        }
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while true {
            let reply = try request(.status(target: target), json: true)
            guard reply.exitCode == 0 else { finish(reply) }
            let status = try JSONDecoder().decode(AgentPaneStatus.self, from: Data(reply.output.utf8))
            if status.isFinished || status.report != nil {
                if json {
                    print(reply.output)
                } else {
                    print(status.report ?? "\(status.agent ?? "The helper") finished without a report. See `nems read \(status.handle)`.")
                }
                exit(0)
            }
            if let deadline, Date() > deadline {
                fail("nems: \(status.handle) is still \(status.state) after \(Int(timeout ?? 0)) s", code: 3)
            }
            Thread.sleep(forTimeInterval: 1)
        }
    }

    // MARK: - Agent hooks

    /// `nems hook [claude|grok]`: an agent's hook, its JSON on standard input. Tells the
    /// server what the agent is asking, so phones can show all of it. Prints nothing (the
    /// agents read a hook's output) and always succeeds, so it can't get in the agent's way.
    static func hook(_ arguments: [String]) -> Never {
        let environment = ProcessInfo.processInfo.environment
        let input = FileHandle.standardInput.readDataToEndOfFile()
        let event = arguments.first == "grok" ? AgentHookEvent.grok(input) : AgentHookEvent.claudeCode(input)
        let transcript = AgentHookEvent.transcriptPath(input).map { AgentHookEvent.transcript(path: $0) }
        let events = [transcript, event == .ignore ? nil : event].compactMap { $0 }
        guard !events.isEmpty,
              let id = (environment["NEMS_PANE_ID"] ?? environment["NEMS_SESSION_ID"]).flatMap(UUID.init(uuidString:))
        else { exit(0) }
        let socket = environment["NEMS_SOCKET_PATH"] ?? environment["NEMS_SOCKET"] ?? NemsPaths.socket.path
        if let fd = try? UnixSocket.connect(path: socket) {
            let connection = BlockingFrames(fd: fd)
            try? connection.send(.message(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "nems-hook")))
            for event in events {
                try? connection.send(.message(ClientMessage.agentHook(id: id, event: event)))
            }
            connection.close()
        }
        exit(0)
    }

    // MARK: - Talking to the server

    /// A browser command, with its files handled here, in the agent's own session: a state
    /// to load is read here and sent along, and a screenshot or saved state comes back as
    /// bytes and is written here. Nems never touches a file an agent names, so a sandboxed
    /// agent can't use it to reach past its sandbox.
    static func browserRequest(_ command: BrowserCommand, json: Bool = false) throws -> AgentControlReply {
        var command = command
        command.deliversFiles = true
        var saveTo: String?
        switch command.verb {
        case .screenshot(let path, let target, let fullPage, let width):
            let path = path ?? defaultScreenshotPath()
            command.verb = .screenshot(path: path, target: target, fullPage: fullPage, width: width)
            saveTo = path
        case .saveState(let path):
            saveTo = path
        case .loadState(let path):
            guard let data = FileManager.default.contents(atPath: path) else { throw Failure("can't read \(path).") }
            command.verb = .loadStateContents(data: data, from: path)
        default:
            break
        }
        let reply = try request(.browser(command), json: json, waitingUpTo: command.replyDeadline)
        // An older app writes the file itself and sends none back.
        if reply.exitCode == 0, let file = reply.file, let saveTo {
            let url = URL(fileURLWithPath: saveTo)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try file.write(to: url, options: .atomic)
            } catch {
                return .failure("couldn't write \(saveTo): \(error.localizedDescription)")
            }
        }
        return reply
    }

    /// A new file in the temporary folder, where every session may write.
    private static func defaultScreenshotPath() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return FileManager.default.temporaryDirectory
            .appending(path: "Nems Screenshots/browser-\(formatter.string(from: Date())).png").path
    }

    static func request(_ action: AgentControlAction, json: Bool = false, waitingUpTo seconds: TimeInterval = 30) throws -> AgentControlReply {
        let environment = ProcessInfo.processInfo.environment
        let caller = (environment["NEMS_PANE_ID"] ?? environment["NEMS_SESSION_ID"]).flatMap(UUID.init(uuidString:))
        let socket = environment["NEMS_SOCKET_PATH"] ?? environment["NEMS_SOCKET"] ?? NemsPaths.socket.path
        let fd: Int32
        do {
            fd = try UnixSocket.connect(path: socket)
        } catch {
            throw Failure("can't reach Nems (\(socket)). Is Nems running?")
        }
        let connection = BlockingFrames(fd: fd)
        defer { connection.close() }
        try connection.send(.message(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "nems-cli")))
        let requestID = UUID()
        let request = AgentControlRequest(caller: caller, action: action, json: json)
        try connection.send(.message(ClientMessage.agentControl(requestID: requestID, request: request)))
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            guard let frame = try connection.receive(until: deadline) else { break }
            guard let message = try? frame.decodeMessage(ServerMessage.self) else { continue }
            switch message {
            case .hello(let version, _) where version != nemsProtocolVersion:
                throw Failure("the Nems server is from another version. Restart it: Nems › Quit + Server, then open Nems.")
            case .agentControlReply(let id, let reply) where id == requestID:
                return reply
            case .error(let text):
                throw Failure("\(text). The Nems server may be from an older version: restart it with Nems › Quit + Server.")
            default:
                continue
            }
        }
        throw Failure("Nems didn't answer in time.")
    }

    // MARK: - Helpers

    struct UsageError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// The words of a message, or standard input for "-".
    static func text(_ words: ArraySlice<String>) throws -> String {
        if words.count == 1, words.first == "-" {
            let input = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            return input.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let text = words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw UsageError("the text is empty") }
        return text
    }

    private static func option(_ name: String, in arguments: [String]) throws -> String? {
        guard let index = arguments.firstIndex(of: name) else { return nil }
        guard index + 1 < arguments.count else { throw UsageError("\(name) takes a value") }
        return arguments[index + 1]
    }

    static func finish(_ reply: AgentControlReply) -> Never {
        if reply.exitCode == 0 {
            if !reply.output.isEmpty { print(reply.output) }
            exit(0)
        }
        fail("nems: \(reply.output)", code: reply.exitCode)
    }

    private static func fail(_ message: String, code: Int32 = 1) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }
}

/// Frames over a blocking socket: the tool sends one request and waits for its answer.
final class BlockingFrames {
    private let fd: Int32
    private var decoder = FrameDecoder()

    init(fd: Int32) {
        self.fd = fd
        UnixSocket.setNoSigPipe(fd)
    }

    func send(_ frame: Frame) throws {
        let bytes = frame.encoded()
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress! + offset, $0.count - offset) }
            if written > 0 {
                offset += written
            } else if errno != EINTR {
                throw POSIXError(.EPIPE)
            }
        }
    }

    /// The next frame, or nil if the server hung up or nothing came before `deadline`.
    func receive(until deadline: Date) throws -> Frame? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            if let frame = try decoder.next() { return frame }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
            guard poll(&poller, 1, wait) > 0 else { return nil }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                decoder.append(Data(buffer[0..<count]))
            } else if count < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }

    func close() {
        Darwin.close(fd)
    }
}
