import Foundation
import GhosttyTerminal
import NemsAgents
import NemsProtocol

/// Agents controlling agents: answers the `nems` tool (run, send, status, read, list,
/// report) and sends each helper's report back into the agent that started it.
final class AgentControl {
    static let shared = AgentControl()

    /// What is known about a helper started with `nems run`, for its current task.
    private struct Helper {
        var hasWorked = false
        /// Its turn ended after working on the task.
        var isFinished = false
        /// The helper already reported this turn (with `nems report`, or its last
        /// message), so finishing doesn't send a second report.
        var reportedThisTurn = false
        var report: String?
        /// The open menu question its parent was told about, so it's told once.
        var announcedQuestion: String?
        /// The agent it was started with quit. Whatever runs in the pane next (the user
        /// starting another agent there) isn't the parent's task, so it's not followed.
        var hasQuit = false
    }

    private var helpers: [UUID: Helper] = [:]
    /// When each parent may get its next report: two arriving together would be pasted
    /// before either is submitted, and read as one message.
    private var nextDelivery: [UUID: Date] = [:]
    private static let deliverySpacing: TimeInterval = 1.5
    private var model: AppModel { AppModel.shared }
    private var registry: TerminalRegistry { TerminalRegistry.shared }

    // MARK: - Requests

    func handle(_ request: AgentControlRequest, id requestID: UUID) {
        // Browser commands wait on pages (and on the user), so they answer later.
        if case .browser(let command) = request.action {
            Task { @MainActor in
                let reply = await BrowserControl.perform(command, caller: request.caller, sandboxed: request.sandboxed == true)
                ServerClient.shared.send(.agentControlReply(requestID: requestID, reply: reply))
            }
            return
        }
        // So do simulator commands: booting one takes a while.
        if case .simulator(let command) = request.action {
            Task { @MainActor in
                let reply = await SimulatorControl.perform(command, caller: request.caller, sandboxed: request.sandboxed == true, json: request.json)
                ServerClient.shared.send(.agentControlReply(requestID: requestID, reply: reply))
            }
            return
        }
        let reply: AgentControlReply
        do {
            reply = try answer(request)
        } catch let error as ControlError {
            reply = .failure(error.message)
        } catch {
            reply = .failure("\(error)")
        }
        ServerClient.shared.send(.agentControlReply(requestID: requestID, reply: reply))
    }

    private struct ControlError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// A sandboxed caller (the server vouches for `caller`) only reaches the helpers it
    /// started: typing into another pane's agent, or reading its screen, would reach past
    /// its own sandbox.
    private func checkSandboxed(_ request: AgentControlRequest) throws {
        guard let caller = request.caller, model.paneContext(caller) != nil else { throw ControlError("this pane is gone.") }
        func ownHelper(_ target: String) throws {
            guard model.paneContext(try resolve(target))?.pane.parentPaneID == caller else {
                throw ControlError("a sandboxed pane can only reach the helpers it started.")
            }
        }
        switch request.action {
        case .send(let target, _), .read(let target, _), .status(let target?): try ownHelper(target)
        case .run, .status(nil), .list, .report, .browser, .simulator: break
        }
    }

    private func answer(_ request: AgentControlRequest) throws -> AgentControlReply {
        let sandboxed = request.sandboxed == true
        if sandboxed { try checkSandboxed(request) }
        switch request.action {
        case .run(let agent, let task, let foreground, let directory):
            return try run(agent: agent, task: task, foreground: foreground, directory: directory, caller: request.caller, sandboxed: sandboxed, json: request.json)

        case .send(let target, let message):
            let pane = try resolve(target)
            guard pane != request.caller else { throw ControlError("that's your own pane.") }
            ServerClient.shared.send(.typeText(id: pane, text: message, submit: true))
            return AgentControlReply(output: "Sent to \(handle(pane)).")

        case .status(let target?):
            let pane = try resolve(target)
            return try reply(for: [status(of: pane)], json: request.json, single: true)

        case .status(nil):
            guard let caller = request.caller else { throw ControlError("give a tab: nems status <tab>") }
            let children = model.allPanes.filter { $0.pane.parentPaneID == caller }.map(\.pane.id)
            guard !children.isEmpty else {
                throw ControlError("you haven't started any helpers. To look at another tab: nems status <tab>")
            }
            return try reply(for: children.map(status(of:)), json: request.json, single: false)

        case .read(let target, let lines):
            let pane = try resolve(target)
            guard let screen = registry.existingTerminal(pane)?.session.readViewportText() else {
                throw ControlError("\(handle(pane)) shows nothing yet.")
            }
            var rows = screen.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\u{0}", with: "") }
            while rows.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { rows.removeLast() }
            return AgentControlReply(output: rows.suffix(lines).joined(separator: "\n"))

        case .list:
            let panes = model.allPanes.map(\.pane).filter { pane in
                if sandboxed { return pane.parentPaneID == request.caller }
                return registry.status(for: pane.id) != nil || pane.parentPaneID != nil
            }
            if panes.isEmpty, !request.json { return AgentControlReply(output: "No agents are running in Nems.") }
            return try reply(for: panes.map { try status(of: $0.id) }, json: request.json, single: false)

        case .browser, .simulator:
            throw ControlError("browser and simulator commands are answered on their own.")

        case .report(let text):
            guard let caller = request.caller, let parent = model.paneContext(caller)?.pane.parentPaneID else {
                throw ControlError("no agent started this one with `nems run`, so there is nobody to report to.")
            }
            var helper = helpers[caller] ?? Helper()
            helper.report = text
            helper.reportedThisTurn = true
            helpers[caller] = helper
            let delivered = deliver(report: text, from: caller, to: parent)
            return AgentControlReply(output: delivered
                ? "Report sent to \(handle(parent))."
                : "Saved. \(handle(parent)) isn't running an agent now; it can read the report with `nems status \(handle(caller))`.")
        }
    }

    // MARK: - Starting helpers

    private func run(agent: String, task: String, foreground: Bool, directory: String?, caller: UUID?, sandboxed: Bool, json: Bool) throws -> AgentControlReply {
        // Typed into a shell, so only a plain command name.
        guard agent.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            throw ControlError("“\(agent)” isn't an agent command (for example claude, codex, gemini).")
        }
        let context = caller.flatMap(model.paneContext)
        // The helper gets the caller's sandbox (`openHelperPane`). A folder outside it would
        // become writable for the helper, so a sandboxed caller can't pick one.
        if sandboxed, let context, let directory,
           let scope = model.sandboxPolicy(for: context.pane, in: context.workspace)?.workspace {
            let folder = (directory as NSString).standardizingPath
            guard folder == scope || folder.hasPrefix(scope + "/") else {
                throw ControlError("a sandboxed pane can only start helpers inside \(scope).")
            }
        }
        Analytics.track("helper_started", ["agent": AgentCatalog.canonicalID(agent) ?? "other"])
        let prompt = caller == nil ? task : task + Self.reportInstructions(parent: handle(caller!))
        let command = Self.command(agent: agent, prompt: prompt)
        // Next to the agent that asked, in its tab; from outside Nems, in a new tab.
        let opened = if let caller, context != nil {
            model.openHelperPane(runningCommand: command, in: directory, beside: caller, focus: foreground)
        } else {
            model.openTab(runningCommand: command, in: directory, workspace: nil, after: nil, parent: nil, select: foreground)
        }
        guard let pane = opened else { throw ControlError("there is no workspace to open a tab in.") }
        helpers[pane] = Helper()
        if json {
            return try reply(for: [status(of: pane)], json: true, single: true)
        }
        let name = AgentCatalog.canonicalID(agent).map(AgentCatalog.displayName(for:)) ?? agent
        var lines = ["Started \(name) as \(handle(pane)) \(context == nil ? "in a new tab" : "in a new pane next to yours")."]
        if caller != nil {
            lines.append("Its report will be typed into your input when it finishes. Meanwhile: nems status \(handle(pane)), nems read \(handle(pane)), or nems wait \(handle(pane)).")
        }
        return AgentControlReply(output: lines.joined(separator: "\n"))
    }

    /// The agent started with its task as the first prompt, for the agents that take one
    /// on the command line; others get it as their argument.
    private static func command(agent: String, prompt: String) -> String {
        let quoted = shellQuoted(prompt)
        switch AgentCatalog.canonicalID(agent) ?? agent {
        case "gemini": return "\(agent) -i \(quoted)"
        case "claude": return "\(launcher(agent)) \(quoted)"
        default: return "\(agent) \(quoted)"
        }
    }

    /// Nems' own `claude` by its full path, when it's installed: it adds the hooks that
    /// send whole questions to phones. Typed by name, the user's startup files decide
    /// which `claude` runs, and many put their own folder (~/.local/bin) ahead of Nems'.
    private static func launcher(_ agent: String) -> String {
        let wrapper = NemsPaths.bin.appending(path: "claude")
        guard FileManager.default.isExecutableFile(atPath: wrapper.path) else { return agent }
        return shellQuoted(wrapper.path)
    }

    /// Single quotes for any shell; line breaks as `$'…'` where the shell knows it, so
    /// the typed command stays on one line.
    private static func shellQuoted(_ text: String) -> String {
        let shell = (ProcessInfo.processInfo.environment["SHELL"] as NSString?)?.lastPathComponent ?? "zsh"
        guard text.contains("\n"), shell == "zsh" || shell == "bash" else {
            return "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
        }
        let escaped = text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "$'" + escaped + "'"
    }

    private static func reportInstructions(parent: String) -> String {
        """


        ---
        You were started by another agent through Nems (its handle is \(parent)). When you \
        are done, run this once, with a short summary of what you did and anything it needs \
        to know: nems report "<your summary>"
        """
    }

    // MARK: - Reports

    /// Follows helpers: one that worked on its task and stopped without reporting sends
    /// its last message instead.
    func statusChanged(_ id: UUID, from old: AgentStatus?, to new: AgentStatus?) {
        guard let parent = model.paneContext(id)?.pane.parentPaneID else { return }
        var helper = helpers[id] ?? Helper()
        defer { helpers[id] = helper }
        // The agent quit: its status went away and no agent runs in the pane.
        if helper.hasWorked, new == nil, registry.detectedAgents[id] == nil {
            helper.hasQuit = true
            helper.isFinished = true
        }
        guard !helper.hasQuit else { return }
        // The first look at a new pane is recorded without a change, so working may only
        // show as where it came from.
        if old?.state == .working { helper.hasWorked = true }
        switch new?.state {
        case .working?:
            // A new turn (its first task, or a message sent to it): a new report is due.
            if helper.isFinished || !helper.hasWorked { helper.reportedThisTurn = false }
            helper.hasWorked = true
            helper.isFinished = false
            helper.announcedQuestion = nil
        case .done?, .idle?, .error?, .blocked? where new?.state != .blocked || new?.kind == .question:
            guard helper.hasWorked, !helper.isFinished, old?.state == .working || old?.state == .blocked else { return }
            let terminal = registry.existingTerminal(id)
            let screen = terminal?.session.readViewportText() ?? ""
            // "Blocked, question" the agent says itself (Claude Code's AskUserQuestion), not
            // one read from the end of its turn: mid-turn, even before its menu is drawn.
            let asksMidTurn = new?.state == .blocked && registry.questions[id] == nil
            // A menu open on screen (Claude Code's questions): mid-turn, waiting for a
            // pick, not finished. The parent hears it once; the report comes at the end.
            if new?.state == .blocked,
               let question = PendingQuestion.openMenu(in: screen) ?? (asksMidTurn ? new?.message ?? "" : nil) {
                guard helper.announcedQuestion != question else { return }
                helper.announcedQuestion = question
                let asked = question.isEmpty ? "" : "\n\n\(question)"
                deliver(report: "It's answered in its pane; its report comes when it finishes.", from: id, to: parent,
                        event: "is waiting for an answer\(asked)\n\n")
                return
            }
            // The status was read from an earlier look at the screen; if the screen now
            // shows the agent working (Codex between answered questions and its next step),
            // it didn't finish. Its next look publishes working again.
            if registry.serverStatuses[id] == nil, let agent = registry.detectedAgents[id], let terminal,
               ScreenDetector.shared.detect(agent: agent, screen: screen, title: terminal.rawTitle, progress: terminal.progressReport).state == .working {
                return
            }
            // A turn that ends with a question in its text waits for an answer: that's
            // finishing too, and the question is the report.
            helper.isFinished = true
            guard !helper.reportedThisTurn else { return }
            helper.reportedThisTurn = true
            let message = PendingQuestion.lastMessageText(in: screen)
            helper.report = message
            deliver(report: message ?? "It finished without a report; read its screen with `nems read \(handle(id))`.", from: id, to: parent)
        default:
            break
        }
    }

    /// Types the report into the parent's agent. Not into a plain shell, where it would
    /// run as a command.
    @discardableResult
    private func deliver(report: String, from helper: UUID, to parent: UUID, event: String = "finished:\n\n") -> Bool {
        guard registry.status(for: parent) != nil || registry.detectedAgents[parent] != nil else { return false }
        let agent = registry.status(for: helper)?.agent ?? "The helper"
        let message = "[nems] \(agent) (\(handle(helper)), started by you) \(event)\(report)"
        let now = Date()
        let at = max(now, nextDelivery[parent] ?? now)
        nextDelivery[parent] = at.addingTimeInterval(Self.deliverySpacing)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(at.timeIntervalSince(now)))
            ServerClient.shared.send(.typeText(id: parent, text: message, submit: true))
        }
        return true
    }

    // MARK: - Panes

    /// Short name of a pane for the `nems` tool: the start of its id.
    func handle(_ pane: UUID) -> String {
        String(pane.uuidString.lowercased().prefix(6))
    }

    /// A pane by handle (or longer id prefix), tab title, or "workspace/tab".
    private func resolve(_ target: String) throws -> UUID {
        let query = target.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { throw ControlError("give a tab handle or title.") }
        let panes = model.allPanes
        if query.count >= 4 {
            let byID = panes.filter { $0.pane.id.uuidString.lowercased().hasPrefix(query) }
            if byID.count == 1 { return byID[0].pane.id }
        }
        let byTitle = panes.filter { entry in
            let title = model.displayTitle(ofPane: entry.pane.id).lowercased()
            return title == query || "\(entry.workspace.name.lowercased())/\(title)" == query
        }
        switch byTitle.count {
        case 1: return byTitle[0].pane.id
        case 0: throw ControlError("no tab “\(target)”. `nems list` shows the agents and their handles.")
        default:
            let handles = byTitle.map { handle($0.pane.id) }.joined(separator: ", ")
            throw ControlError("“\(target)” matches several panes (\(handles)); use a handle.")
        }
    }

    private func status(of pane: UUID) throws -> AgentPaneStatus {
        guard let context = model.paneContext(pane) else { throw ControlError("\(handle(pane)) is closed.") }
        let agentStatus = registry.status(for: pane)
        let terminal = registry.existingTerminal(pane)
        let helper = helpers[pane]
        return AgentPaneStatus(
            handle: handle(pane),
            workspace: context.workspace.name,
            tab: model.displayTitle(ofPane: pane),
            agent: agentStatus?.agent ?? registry.detectedAgents[pane].map(AgentCatalog.displayName(for:)),
            state: agentStatus.map { Self.stateName($0.state) } ?? (terminal?.exitStatus != nil ? "exited" : "shell"),
            directory: terminal?.currentDirectory ?? context.pane.workingDirectory,
            question: registry.questions[pane],
            parent: context.pane.parentPaneID.map(handle),
            report: helper?.report,
            isFinished: terminal?.exitStatus != nil || (helper.map(\.isFinished)
                // Not seen working since Nems started (it was relaunched): an agent at
                // rest is finished.
                ?? (context.pane.parentPaneID != nil && [.done, .idle].contains(agentStatus?.state)))
        )
    }

    private static func stateName(_ state: AgentState) -> String {
        switch state {
        case .working: "working"
        case .blocked: "needs-you"
        case .done: "done"
        case .idle: "idle"
        case .error: "error"
        }
    }

    private func reply(for statuses: [AgentPaneStatus], json: Bool, single: Bool) throws -> AgentControlReply {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = single ? try encoder.encode(statuses[0]) : try encoder.encode(statuses)
            return AgentControlReply(output: String(decoding: data, as: UTF8.self))
        }
        let lines = statuses.map { status in
            var line = "\(status.handle)  \(status.state.padding(toLength: 9, withPad: " ", startingAt: 0))  \(status.agent ?? "shell") — \(status.workspace) › \(status.tab)"
            if let parent = status.parent { line += "  (helper of \(parent))" }
            if let question = status.question { line += "\n        asks: \(question)" }
            if single, let report = status.report { line += "\n\nReport:\n\(report)" }
            return line
        }
        return AgentControlReply(output: lines.joined(separator: "\n"))
    }
}
