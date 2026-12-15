import Foundation
import Darwin
import IOKit.pwr_mgt
import os
import NemsProtocol
import NemsRemote
import NemsPowerHelper

/// Scheduled tasks, run by the server so they happen with no Nems window open. Each run
/// is a session of its own (`run.id`), started with nobody attached; its output is
/// captured whole to a file and indexed for history search like any session's.
///
/// Files, in `directory`: `tasks.json`, `runs.json`, and `output/<run id>.txt` (`.raw`
/// while it runs). All state is confined to the server's queue.
final class Scheduler: @unchecked Sendable {
    static let log = Logger(subsystem: "app.nems.server", category: "scheduler")

    private unowned let server: NemsServer
    private let directory: URL
    /// The `nems` tool, which runs agents for scheduled runs; nil runs them directly.
    private let nemsTool: URL?
    private var tasks: [ScheduledTask] = []
    /// Every kept run, newest first.
    private var runs: [ScheduledRun] = []
    private var retentionDays = 30
    private var timer: DispatchSourceTimer?
    /// Fires at the next due time exactly; `timer` is the backstop (and notices sleeps).
    private var nextFire: DispatchSourceTimer?
    private var subscribers: Set<ObjectIdentifier> = []
    private var active: [UUID: ActiveRun] = [:]
    private var isPublishQueued = false
    private var lastPrune = Date.distantPast
    private var sleepAssertion: IOPMAssertionID?
    private let waker = MacWaker()
    private var canWakeMac = false

    /// A run in progress.
    private struct ActiveRun {
        var raw: FileHandle?
        var rawBytes = 0
        var ifAsks: ScheduledTask.AskPolicy
        var notify: ScheduledTask.NotifyPolicy
        var header: [String]
        /// A question from `nems approvals` waiting for the user, and who to answer.
        var pending: (requestID: UUID, client: ObjectIdentifier)?
        var pendingTimeout: DispatchWorkItem?
        /// Why it was stopped, when it was.
        var stopReason: String?
        var stopNotifies = false
    }

    /// The most output kept from one run; the rest is cut (the end is what matters, but a
    /// runaway loop mustn't fill the disk).
    static let maxRawBytes = 64 * 1024 * 1024

    init(server: NemsServer, directory: URL, nemsTool: URL?) {
        self.server = server
        self.directory = directory
        self.nemsTool = nemsTool
    }

    private var tasksFile: URL { directory.appending(path: "tasks.json") }
    private var runsFile: URL { directory.appending(path: "runs.json") }
    private var settingsFile: URL { directory.appending(path: "settings.json") }
    private var outputDirectory: URL { directory.appending(path: "output", directoryHint: .isDirectory) }
    private func textFile(_ id: UUID) -> URL { outputDirectory.appending(path: "\(id.uuidString).txt") }
    private func rawFile(_ id: UUID) -> URL { outputDirectory.appending(path: "\(id.uuidString).raw") }

    // MARK: - Lifecycle

    func start() {
        try? FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        tasks = (try? Data(contentsOf: tasksFile)).flatMap { try? decoder.decode([ScheduledTask].self, from: $0) } ?? []
        runs = (try? Data(contentsOf: runsFile)).flatMap { try? decoder.decode([ScheduledRun].self, from: $0) } ?? []
        if let data = try? Data(contentsOf: settingsFile),
           let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let days = settings["retentionDays"] as? Int {
            retentionDays = days
        }
        // Runs the last server was in the middle of: it went away with them.
        for index in runs.indices where runs[index].outcome.isActive {
            runs[index].outcome = .failed
            runs[index].endedAt = runs[index].endedAt ?? Date()
            runs[index].summary = "Nems stopped while it ran"
            runs[index].question = nil
            let raw = rawFile(runs[index].id)
            if let data = try? Data(contentsOf: raw) {
                let lines = ScrollbackText.lines(from: data, limit: 200_000)
                try? Data(lines.joined(separator: "\n").utf8).write(to: textFile(runs[index].id), options: .atomic)
                try? FileManager.default.removeItem(at: raw)
            }
        }
        // A task whose next time went by while no server ran is late (see `tick`).
        for index in tasks.indices where tasks[index].isEnabled && tasks[index].nextRunAt == nil && !tasks[index].schedule.isOnce {
            tasks[index].nextRunAt = tasks[index].schedule.nextDate(after: Date())
        }
        saveTasks()
        saveRuns()

        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        // Wall-clock, so a sleep shows up as lateness (`tick`), not as a pause.
        timer.schedule(wallDeadline: .now() + 2, repeating: 15, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
        updateWakes()
    }

    func stop() {
        timer?.cancel()
        nextFire?.cancel()
        // The sessions are hung up with the server; what they printed is kept.
        for id in Array(active.keys) {
            finish(id, outcome: .failed, exitStatus: nil, reason: "Nems stopped while it ran")
        }
        releaseSleepAssertion()
    }

    // MARK: - Requests

    func handle(_ request: SchedulerRequest, from client: NemsServer.Client, key: ObjectIdentifier) {
        switch request {
        case .subscribe:
            subscribers.insert(key)
            client.connection.send(ServerMessage.scheduler(.state(state)))

        case .save(var task):
            task.nextRunAt = task.isEnabled ? task.schedule.nextDate(after: Date()) : nil
            if let index = tasks.firstIndex(where: { $0.id == task.id }) {
                task.createdAt = tasks[index].createdAt
                tasks[index] = task
            } else {
                tasks.append(task)
            }
            // Its runs carry its new name.
            for index in runs.indices where runs[index].taskID == task.id { runs[index].taskName = task.name }
            saveTasks()
            saveRuns()
            updateWakes()
            aimNextFire()
            changed()

        case .delete(let id):
            tasks.removeAll { $0.id == id }
            saveTasks()
            updateWakes()
            aimNextFire()
            changed()

        case .runNow(let id):
            guard let task = tasks.first(where: { $0.id == id }) else { return }
            start(task, trigger: .manual, scheduledFor: nil)

        case .testRun(let task):
            start(task, trigger: .test, scheduledFor: nil)

        case .stop(let runID):
            stopRun(runID, reason: "Stopped by you", notifies: false)

        case .output(let requestID, let runID):
            let connection = client.connection
            let isActive = active[runID] != nil
            let header = active[runID]?.header ?? []
            let raw = rawFile(runID)
            let text = textFile(runID)
            DispatchQueue.global(qos: .userInitiated).async {
                let output: String
                if isActive {
                    let data = (try? Data(contentsOf: raw)) ?? Data()
                    output = (header + ScrollbackText.lines(from: data, limit: 200_000)).joined(separator: "\n")
                } else {
                    output = (try? String(contentsOf: text, encoding: .utf8)) ?? ""
                }
                connection.send(ServerMessage.scheduler(.output(requestID: requestID, runID: runID, text: output)))
            }

        case .answer(let runID, let allow):
            answer(runID, allow: allow, reason: allow ? nil : "The user refused this.")

        case .markSeen(let ids):
            let set = Set(ids)
            var any = false
            for index in runs.indices where set.contains(runs[index].id) && !runs[index].isSeen && !runs[index].outcome.isActive {
                runs[index].isSeen = true
                any = true
            }
            if any {
                saveRuns()
                changed()
            }

        case .setRetention(let days):
            retentionDays = max(1, days)
            if let data = try? JSONSerialization.data(withJSONObject: ["retentionDays": retentionDays]) {
                try? data.write(to: settingsFile, options: .atomic)
            }
            prune()
            changed()

        case .ask(let requestID, let runID, let tool, let detail):
            ask(requestID: requestID, runID: runID, tool: tool, detail: detail, client: client, key: key)
        }
    }

    func clientDisconnected(_ key: ObjectIdentifier) {
        subscribers.remove(key)
        // The agent's `nems approvals` went away (the agent ended): nobody to answer now.
        for (id, run) in active where run.pending?.client == key {
            active[id]?.pending = nil
            active[id]?.pendingTimeout?.cancel()
            setOutcome(id, .running, question: nil)
        }
    }

    // MARK: - Timing

    private func tick() {
        let now = Date()
        var changedTasks = false
        var soon = false
        for task in tasks where task.isEnabled {
            guard let due = task.nextRunAt else { continue }
            if due > now {
                // Keep the Mac awake for a run about to start (after a scheduled wake, the
                // Mac would otherwise go back to sleep within a minute or two).
                if due.timeIntervalSince(now) < 180 { soon = true }
                continue
            }
            guard let index = tasks.firstIndex(where: { $0.id == task.id }) else { continue }
            tasks[index].nextRunAt = task.schedule.nextDate(after: now)
            changedTasks = true
            // More than two minutes late: the Mac was asleep, or no server ran.
            if now.timeIntervalSince(due) > 120 {
                switch task.ifAsleep {
                case .skip:
                    record(skipped: task, due: due, reason: "Skipped: the Mac was asleep at \(Schedule.timeOfDay(due))")
                case .wake, .runOnWake:
                    start(task, trigger: .late, scheduledFor: due)
                }
            } else {
                start(task, trigger: .schedule, scheduledFor: due)
            }
            // A one-off task is done with: kept if pinned, else removed once its run ends.
            if task.schedule.isOnce {
                let isRunning = runs.contains { $0.taskID == task.id && $0.outcome.isActive }
                if task.isPinned || isRunning {
                    tasks[index].isEnabled = false
                } else {
                    tasks.removeAll { $0.id == task.id }
                }
            }
        }
        if changedTasks {
            saveTasks()
            updateWakes()
            changed()
        }
        aimNextFire()
        if soon || !active.isEmpty { holdSleepAssertion() } else { releaseSleepAssertion() }
        if now.timeIntervalSince(lastPrune) > 3600 { prune() }
    }

    /// A one-shot timer at the earliest due time, so runs start on the minute.
    private func aimNextFire() {
        nextFire?.cancel()
        nextFire = nil
        guard let due = tasks.filter(\.isEnabled).compactMap(\.nextRunAt).min() else { return }
        let timer = DispatchSource.makeTimerSource(queue: server.queue)
        timer.schedule(wallDeadline: .now() + max(0, due.timeIntervalSinceNow) + 0.05, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.tick() }
        nextFire = timer
        timer.resume()
    }

    /// Asks the Keep Awake helper to wake the Mac shortly before the next runs of tasks
    /// that want it.
    private func updateWakes() {
        let horizon = Date().addingTimeInterval(8 * 86_400)
        let dates = tasks
            .filter { $0.isEnabled && $0.ifAsleep == .wake }
            .compactMap(\.nextRunAt)
            .filter { $0 < horizon }
            .map { $0.addingTimeInterval(-120) }
        waker.schedule(Array(Set(dates)).sorted().prefix(32).map { $0 }) { [weak self] ok in
            guard let self else { return }
            self.server.queue.async {
                guard self.canWakeMac != ok else { return }
                self.canWakeMac = ok
                self.changed()
            }
        }
    }

    private func holdSleepAssertion() {
        guard sleepAssertion == nil else { return }
        var id = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                 "Nems is running a scheduled task" as CFString, &id)
        if result == kIOReturnSuccess { sleepAssertion = id }
    }

    private func releaseSleepAssertion() {
        guard let id = sleepAssertion else { return }
        IOPMAssertionRelease(id)
        sleepAssertion = nil
    }

    // MARK: - Runs

    private func start(_ task: ScheduledTask, trigger: ScheduledRun.Trigger, scheduledFor: Date?) {
        // Never twice at once.
        if runs.contains(where: { $0.taskID == task.id && $0.outcome.isActive }) {
            record(skipped: task, due: scheduledFor ?? Date(), reason: "Skipped: the previous run was still going")
            return
        }
        var run = ScheduledRun(taskID: task.id, taskName: task.name, trigger: trigger, scheduledFor: scheduledFor)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: task.directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            run.outcome = .failed
            run.endedAt = Date()
            run.summary = "Folder not found: \(task.directory)"
            insert(run)
            notifyIfWanted(run, policy: task.notify)
            return
        }

        let header = [
            "Scheduled run · \(task.name) · \(Self.headerDate(run.startedAt))",
            "$ " + Self.shownCommand(task.action),
        ]
        var environment = ["NEMS_SCHEDULED_RUN": run.id.uuidString, "NEMS_SCHEDULED_TASK": task.name]
        let command: String
        switch task.action {
        case .command(let line):
            command = line
        case .agent(let agent, let prompt):
            let spec = AgentRunSpec(agent: agent, prompt: prompt, ifAsks: task.ifAsks)
            if let nemsTool, let json = try? JSONEncoder().encode(spec) {
                environment["NEMS_RUN_SPEC"] = String(decoding: json, as: UTF8.self)
                command = "exec " + Self.shellQuoted(nemsTool.path) + " scheduled-run"
            } else {
                command = AgentRunSpec.directCommand(agent: agent, prompt: prompt)
            }
        }
        FileManager.default.createFile(atPath: rawFile(run.id).path, contents: nil)
        let raw = try? FileHandle(forWritingTo: rawFile(run.id))
        active[run.id] = ActiveRun(raw: raw, ifAsks: task.ifAsks, notify: task.notify, header: header)
        insert(run)
        do {
            var spec = SessionSpec(
                id: run.id,
                workingDirectory: task.directory,
                command: command,
                environment: environment,
                columns: 120,
                rows: 40
            )
            spec.readsShellStartupFiles = true
            try server.startScheduledSession(spec, meta: SessionMeta(workspaceID: task.workspaceID, workspace: task.workspaceName,
                                 tab: "Scheduled · \(task.name)", agent: task.action.agent, isIndexed: true))
            Self.log.notice("started \(task.name, privacy: .public) (\(trigger.rawValue, privacy: .public))")
        } catch {
            finish(run.id, outcome: .failed, exitStatus: nil, reason: "Couldn't start: \(error)")
            return
        }
        holdSleepAssertion()
    }

    private func record(skipped task: ScheduledTask, due: Date, reason: String) {
        var run = ScheduledRun(taskID: task.id, taskName: task.name, trigger: .schedule, scheduledFor: due)
        run.outcome = .skipped
        run.endedAt = run.startedAt
        run.summary = reason
        run.isSeen = true
        insert(run)
    }

    private func insert(_ run: ScheduledRun) {
        runs.insert(run, at: 0)
        saveRuns()
        changed()
    }

    /// Output of a session; only runs keep it.
    func output(_ bytes: Data, of id: UUID) {
        guard var run = active[id], let raw = run.raw else { return }
        let room = Self.maxRawBytes - run.rawBytes
        guard room > 0 else { return }
        let chunk = bytes.count > room ? bytes.prefix(room) : bytes
        // The throwing write: a full disk must not take the server down.
        do {
            try raw.write(contentsOf: chunk)
        } catch {
            run.raw = nil
        }
        run.rawBytes += chunk.count
        active[id] = run
    }

    func isRun(_ id: UUID) -> Bool { active[id] != nil }

    /// A run's process ended.
    func sessionExited(_ id: UUID, status: Int32) {
        guard let run = active[id] else { return }
        if let reason = run.stopReason {
            finish(id, outcome: .stopped, exitStatus: status, reason: reason)
        } else {
            finish(id, outcome: status == 0 ? .succeeded : .failed, exitStatus: status, reason: nil)
        }
        // The session has nothing more to show; its output is in the run's file.
        server.queue.async { [weak self] in self?.server.endScheduledSession(id) }
    }

    private func stopRun(_ id: UUID, reason: String, notifies: Bool) {
        guard active[id] != nil else { return }
        active[id]?.stopReason = reason
        active[id]?.stopNotifies = notifies
        answerPending(id, allow: false, reason: reason)
        // Hung up; the exit (or, if it ignores that, the kill) finishes the run.
        server.hangUpScheduledSession(id)
        server.queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.active[id] != nil else { return }
            self.finish(id, outcome: .stopped, exitStatus: nil, reason: reason)
            self.server.endScheduledSession(id)
        }
    }

    private func finish(_ id: UUID, outcome: ScheduledRun.Outcome, exitStatus: Int32?, reason: String?) {
        guard let state = active.removeValue(forKey: id) else { return }
        state.pendingTimeout?.cancel()
        try? state.raw?.close()
        let data = (try? Data(contentsOf: rawFile(id))) ?? Data()
        try? FileManager.default.removeItem(at: rawFile(id))
        var lines = ScrollbackText.lines(from: data, limit: 200_000)
        // Blank lines at the end, and the "logout" an interactive login shell says on exit.
        while let last = lines.last?.trimmingCharacters(in: .whitespaces), last.isEmpty || last == "logout" {
            lines.removeLast()
        }
        let lastLine = Self.summary(of: lines)

        guard let index = runs.firstIndex(where: { $0.id == id }) else { return }
        var run = runs[index]
        run.endedAt = Date()
        run.outcome = outcome
        run.exitStatus = exitStatus
        run.question = nil
        run.summary = reason ?? lastLine.map { String($0.prefix(200)) }
        run.isSeen = !outcome.isBad && !(outcome == .stopped && state.stopNotifies)
        runs[index] = run

        let ending: String = switch outcome {
        case .stopped: "Stopped · \(ScheduledRun.durationText(run.duration ?? 0))" + (reason.map { " · \($0)" } ?? "")
        default: (exitStatus.map { "Exited \($0)" } ?? "Ended") + " · \(ScheduledRun.durationText(run.duration ?? 0))"
        }
        let text = (state.header + lines + ["", ending]).joined(separator: "\n")
        try? Data(text.utf8).write(to: textFile(id), options: .atomic)
        // A one-off task that just had its run removes itself, unless pinned.
        if run.trigger == .schedule || run.trigger == .late,
           let task = tasks.first(where: { $0.id == run.taskID }),
           task.schedule.isOnce, !task.isPinned, !task.isEnabled {
            tasks.removeAll { $0.id == task.id }
            saveTasks()
        }
        saveRuns()
        changed()
        Self.log.notice("\(run.taskName, privacy: .public) ended: \(outcome.rawValue, privacy: .public)")

        if outcome == .failed || (outcome == .stopped && state.stopNotifies) {
            notifyIfWanted(run, policy: state.notify)
        } else if outcome == .succeeded, state.notify == .always {
            notifyIfWanted(run, policy: state.notify)
        }
        if active.isEmpty { releaseSleepAssertion() }
    }

    // MARK: - Asking the user

    private func ask(requestID: UUID, runID: UUID, tool: String, detail: String, client: NemsServer.Client, key: ObjectIdentifier) {
        func reply(_ allow: Bool, _ reason: String?) {
            client.connection.send(ServerMessage.scheduler(.approval(requestID: requestID, allow: allow, reason: reason)))
        }
        guard let run = active[runID] else {
            reply(false, "This scheduled run has ended.")
            return
        }
        let what = detail.isEmpty ? tool : "\(tool): \(detail)"
        switch run.ifAsks {
        case .rulesOnly:
            reply(false, "Not allowed by the approval rules, and nobody is there to ask.")
        case .stop:
            reply(false, "The scheduled task stops when it needs to ask.")
            stopRun(runID, reason: "Stopped: asked to use \(String(what.prefix(160)))", notifies: true)
        case .wait(let minutes):
            // One question at a time: an earlier one still waiting is refused.
            answerPending(runID, allow: false, reason: "Asked something else.")
            active[runID]?.pending = (requestID, key)
            let timeout = DispatchWorkItem { [weak self] in
                self?.stopRun(runID, reason: "Stopped: no answer in \(minutes) min", notifies: true)
            }
            active[runID]?.pendingTimeout = timeout
            server.queue.asyncAfter(deadline: .now() + .seconds(max(1, minutes) * 60), execute: timeout)
            setOutcome(runID, .needsYou, question: String(what.prefix(400)))
            if let updated = runs.first(where: { $0.id == runID }) {
                notifyIfWanted(updated, policy: run.notify)
            }
        }
    }

    private func answer(_ runID: UUID, allow: Bool, reason: String?) {
        guard active[runID]?.pending != nil else { return }
        answerPending(runID, allow: allow, reason: reason)
        setOutcome(runID, .running, question: nil)
    }

    private func answerPending(_ runID: UUID, allow: Bool, reason: String?) {
        guard let pending = active[runID]?.pending else { return }
        active[runID]?.pending = nil
        active[runID]?.pendingTimeout?.cancel()
        active[runID]?.pendingTimeout = nil
        server.clients[pending.client]?.connection.send(ServerMessage.scheduler(.approval(requestID: pending.requestID, allow: allow, reason: reason)))
    }

    private func setOutcome(_ runID: UUID, _ outcome: ScheduledRun.Outcome, question: String?) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        runs[index].outcome = outcome
        runs[index].question = question
        if outcome == .needsYou { runs[index].isSeen = false }
        saveRuns()
        changed()
    }

    // MARK: - Notifications

    private func notifyIfWanted(_ run: ScheduledRun, policy: ScheduledTask.NotifyPolicy) {
        guard policy != .never else { return }
        let event = ServerMessage.scheduler(.notify(run))
        for key in subscribers { server.clients[key]?.connection.send(event) }
        server.remote?.scheduledRunAlert(run)
    }

    // MARK: - State

    private var state: SchedulerState {
        var perTask: [UUID: Int] = [:]
        let shown = runs.filter { run in
            perTask[run.taskID, default: 0] += 1
            return perTask[run.taskID]! <= SchedulerState.runsPerTaskSent
        }
        return SchedulerState(tasks: tasks, runs: shown, retentionDays: retentionDays, canWakeMac: canWakeMac)
    }

    /// Sends the state to the app once this turn of the queue is done.
    private func changed() {
        guard !isPublishQueued else { return }
        isPublishQueued = true
        server.queue.async { [weak self] in
            guard let self else { return }
            self.isPublishQueued = false
            let message = ServerMessage.scheduler(.state(self.state))
            for key in self.subscribers { self.server.clients[key]?.connection.send(message) }
        }
    }

    /// Forgets runs (and their output) older than `retentionDays`.
    private func prune() {
        lastPrune = Date()
        let cutoff = Date().addingTimeInterval(-Double(retentionDays) * 86_400)
        let old = runs.filter { $0.startedAt < cutoff && !$0.outcome.isActive }
        guard !old.isEmpty else { return }
        for run in old { try? FileManager.default.removeItem(at: textFile(run.id)) }
        let ids = Set(old.map(\.id))
        runs.removeAll { ids.contains($0.id) }
        saveRuns()
        changed()
    }

    private func saveTasks() { write(tasks, to: tasksFile) }
    private func saveRuns() { write(runs, to: runsFile) }

    private func write<T: Encodable>(_ value: T, to url: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    // MARK: - Helpers

    /// The line that says how a run ended: the last that isn't blank or an agent's
    /// footer (Codex's "tokens used" and its count), without a leading bullet.
    static func summary(of lines: [String]) -> String? {
        for line in lines.reversed() {
            var text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { continue }
            if text.range(of: #"^[\d.,\s]+$"#, options: .regularExpression) != nil { continue }
            if text == "tokens used" { continue }
            for bullet in ["● ", "• "] where text.hasPrefix(bullet) { text = String(text.dropFirst(bullet.count)) }
            return text
        }
        return nil
    }

    static func headerDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEdMMM")
        let time = DateFormatter()
        time.dateFormat = "HH:mm:ss"
        return formatter.string(from: date) + ", " + time.string(from: date)
    }

    /// The command as the output shows it: `claude -p "Check for outdated…"`.
    static func shownCommand(_ action: ScheduledTask.Action) -> String {
        switch action {
        case .command(let line):
            return line
        case .agent(let agent, let prompt):
            let firstLine = prompt.split(separator: "\n").first.map(String.init) ?? ""
            let short = firstLine.count > 60 ? String(firstLine.prefix(60)) + "…" : (prompt.contains("\n") ? firstLine + "…" : firstLine)
            return AgentRunSpec.shownInvocation(agent) + " \"\(short)\""
        }
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// What `nems scheduled-run` runs: an agent on a prompt, without its interactive screen.
struct AgentRunSpec: Codable {
    var agent: String
    var prompt: String
    var ifAsks: ScheduledTask.AskPolicy

    /// How the agent is started for one prompt, without a person at it.
    static func arguments(agent: String, prompt: String) -> [String] {
        switch agent {
        case "claude": ["claude", "-p", prompt]
        case "codex": ["codex", "exec", prompt]
        case "gemini": ["gemini", "-p", prompt]
        case "grok": ["grok", "-p", prompt]
        case "opencode": ["opencode", "run", prompt]
        default: [agent, prompt]
        }
    }

    static func shownInvocation(_ agent: String) -> String {
        switch agent {
        case "claude": "claude -p"
        case "codex": "codex exec"
        case "gemini": "gemini -p"
        case "grok": "grok -p"
        case "opencode": "opencode run"
        default: agent
        }
    }

    /// For a server without the `nems` tool (tests): the agent straight from the shell.
    static func directCommand(agent: String, prompt: String) -> String {
        arguments(agent: agent, prompt: prompt).map(Scheduler.shellQuoted).joined(separator: " ")
    }
}

/// Wakes the Mac for runs through the Keep Awake helper, which runs as root (setting a
/// wake needs it). Without the helper, runs that wanted a wake run when the Mac wakes.
final class MacWaker: @unchecked Sendable {
    private var connection: NSXPCConnection?
    private let lock = NSLock()

    /// Replaces Nems's scheduled wakes with `dates`; `done` says whether it worked.
    func schedule(_ dates: [Date], done: @escaping @Sendable (Bool) -> Void) {
        let list = dates.map { String($0.timeIntervalSince1970) }.joined(separator: ",")
        let connection = lock.withLock { () -> NSXPCConnection in
            if let connection = self.connection { return connection }
            let connection = NSXPCConnection(machServiceName: PowerHelper.serviceName, options: .privileged)
            connection.remoteObjectInterface = NSXPCInterface(with: PowerHelperProtocol.self)
            connection.invalidationHandler = { [weak self] in self?.lock.withLock { self?.connection = nil } }
            connection.resume()
            self.connection = connection
            return connection
        }
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in done(false) } as? PowerHelperProtocol
        guard let proxy else {
            done(false)
            return
        }
        proxy.scheduleWakes(list) { ok in done(ok) }
    }
}
