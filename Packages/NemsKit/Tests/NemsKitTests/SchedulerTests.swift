import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite struct ScheduleTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    @Test func weekdaysSkipTheWeekend() {
        // Friday 11 December 2026, after 09:00: next is Monday.
        let schedule = Schedule.days(weekdays: [2, 3, 4, 5, 6], hour: 9, minute: 0)
        #expect(schedule.nextDate(after: date("2026-12-11 09:30"), calendar: calendar) == date("2026-12-14 09:00"))
        #expect(schedule.nextDate(after: date("2026-12-11 08:59"), calendar: calendar) == date("2026-12-11 09:00"))
        // Exactly at the time is not "after" it.
        #expect(schedule.nextDate(after: date("2026-12-11 09:00"), calendar: calendar) == date("2026-12-14 09:00"))
        #expect(schedule.summary(calendar: calendar) == "Weekdays at 09:00")
        #expect(Schedule.days(weekdays: [], hour: 9, minute: 0).nextDate(after: Date(), calendar: calendar) == nil)
    }

    @Test func everyFewHoursCountsFromMidnight() {
        let schedule = Schedule.everyHours(4, minute: 15)
        #expect(schedule.nextDate(after: date("2026-12-11 09:30"), calendar: calendar) == date("2026-12-11 12:15"))
        #expect(schedule.nextDate(after: date("2026-12-11 23:00"), calendar: calendar) == date("2026-12-12 00:15"))
        #expect(Schedule.everyHours(4, minute: 0).summary() == "Every 4 hours")
    }

    @Test func monthlyOnADayAMonthLacksRunsOnItsLastDay() {
        let schedule = Schedule.monthly(day: 31, hour: 8, minute: 0)
        #expect(schedule.nextDate(after: date("2027-02-01 00:00"), calendar: calendar) == date("2027-02-28 08:00"))
        #expect(schedule.nextDate(after: date("2027-02-28 09:00"), calendar: calendar) == date("2027-03-31 08:00"))
    }

    @Test func onceIsOnlyInTheFuture() {
        let when = date("2026-12-18 16:00")
        #expect(Schedule.once(when).nextDate(after: date("2026-12-11 09:00")) == when)
        #expect(Schedule.once(when).nextDate(after: date("2026-12-18 16:00")) == nil)
    }

    @Test func cronLines() {
        let office = Schedule.cron("*/15 9-17 * * 1-5")
        #expect(office.nextDate(after: date("2026-12-11 17:50"), calendar: calendar) == date("2026-12-14 09:00"))
        #expect(office.nextDate(after: date("2026-12-11 10:01"), calendar: calendar) == date("2026-12-11 10:15"))
        // Both day fields restricted: either one is enough (the 1st, or any Sunday).
        let either = Schedule.cron("0 0 1 * 0")
        #expect(either.nextDate(after: date("2026-12-11 00:00"), calendar: calendar) == date("2026-12-13 00:00"))
        // Sunday as 7.
        #expect(Schedule.cron("30 3 * * 7").nextDate(after: date("2026-12-11 00:00"), calendar: calendar) == date("2026-12-13 03:30"))
        #expect(CronLine("not a cron line") == nil)
        #expect(CronLine("61 * * * *") == nil)
        #expect(CronLine("* * * *") == nil)
        #expect(Schedule.cron("0 0 30 2 *").nextDate(after: Date(), calendar: calendar) == nil)
    }

    @Test func tasksKeepDecodingTheirShape() throws {
        let task = ScheduledTask(name: "Nightly", action: .agent(agent: "claude", prompt: "Run the tests"),
                                 workspaceID: UUID(), workspaceName: "Nems", directory: "/tmp",
                                 schedule: .days(weekdays: [1, 2, 3, 4, 5, 6, 7], hour: 2, minute: 0),
                                 ifAsks: .wait(minutes: 30))
        let data = try JSONEncoder().encode(task)
        #expect(try JSONDecoder().decode(ScheduledTask.self, from: data) == task)
        #expect(task.schedule.summary() == "Every day at 02:00")
    }

    @Test func claudeProgressReadsAsLines() {
        var formatter = ClaudeStreamFormatter(directory: "/work")
        func lines(_ json: String) -> [String] { formatter.lines(for: Data(json.utf8)) }
        #expect(lines(#"{"type":"system","subtype":"init"}"#).isEmpty)
        #expect(lines(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Read","input":{"file_path":"/work/Package.swift"}}]}}"#)
                == ["● Read Package.swift"])
        #expect(lines(#"{"type":"assistant","message":{"content":[{"type":"text","text":"3 safe updates found.\nswift-nio"}]}}"#)
                == ["● 3 safe updates found.", "  swift-nio"])
        #expect(lines(#"{"type":"user","message":{"content":[{"type":"tool_result","is_error":true,"content":"Permission denied\nmore"}]}}"#)
                == ["  ✗ Permission denied"])
        // The result repeats the last message: not printed twice.
        #expect(lines(#"{"type":"result","is_error":false,"result":"3 safe updates found.\nswift-nio"}"#).isEmpty)
        #expect(lines(#"{"type":"result","is_error":true,"subtype":"error_max_turns","result":"","permission_denials":[{"tool_name":"Bash","tool_input":{"command":"rm -rf build"}}]}"#)
                == ["✗ Refused: $ rm -rf build", "✗ Claude Code stopped with an error (error_max_turns)"])
        #expect(formatter.isError)
        #expect(lines("plain text") == ["plain text"])
    }
}

@Suite(.serialized) struct SchedulerServerTests {
    final class Inbox: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [SchedulerEvent] = []

        func receive(_ frame: Frame) {
            guard case .control = frame, case .scheduler(let event)? = try? frame.decodeMessage(ServerMessage.self) else { return }
            lock.withLock { events.append(event) }
        }

        var all: [SchedulerEvent] { lock.withLock { events } }
        var state: SchedulerState? {
            all.compactMap { if case .state(let state) = $0 { state } else { nil } }.last
        }
        func run(of task: UUID) -> ScheduledRun? { state?.runs.first { $0.taskID == task } }
        func output(_ requestID: UUID) -> String? {
            all.compactMap { if case .output(let id, _, let text) = $0, id == requestID { text } else { nil } }.first
        }
        func approval(_ requestID: UUID) -> (Bool, String?)? {
            all.compactMap { if case .approval(let id, let allow, let reason) = $0, id == requestID { (allow, reason) } else { nil } }.first
        }
    }

    struct Rig {
        let server: NemsServer
        let app: FrameConnection
        let inbox: Inbox
        let socket: String
        let base: URL

        func send(_ request: SchedulerRequest) {
            app.send(ClientMessage.scheduler(request))
        }

        func connect() throws -> (FrameConnection, Inbox) {
            let connection = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.scheduler.other"))
            let inbox = Inbox()
            connection.onFrame = { inbox.receive($0) }
            connection.start()
            return (connection, inbox)
        }
    }

    private func makeRig() throws -> Rig {
        let base = FileManager.default.temporaryDirectory.appending(path: "nems-scheduler-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let socket = base.appending(path: "s.sock").path
        let server = NemsServer(socketPath: socket, scheduledDirectory: base.appending(path: "scheduled"), shell: "/bin/sh")
        try server.start()
        let app = FrameConnection(fd: try UnixSocket.connect(path: socket), queue: DispatchQueue(label: "test.scheduler.app"))
        let inbox = Inbox()
        app.onFrame = { inbox.receive($0) }
        app.start()
        app.send(ClientMessage.hello(protocolVersion: nemsProtocolVersion, client: "Nems.app"))
        app.send(ClientMessage.scheduler(.subscribe))
        return Rig(server: server, app: app, inbox: inbox, socket: socket, base: base)
    }

    private func task(_ command: String, ifAsks: ScheduledTask.AskPolicy = .wait(minutes: 30)) -> ScheduledTask {
        ScheduledTask(name: "Test task", action: .command(command), workspaceID: nil, workspaceName: "Tests",
                      directory: NSTemporaryDirectory(), schedule: .days(weekdays: [2], hour: 3, minute: 0), ifAsks: ifAsks)
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(20_000)
        }
        return condition()
    }

    @Test func aRunKeepsItsWholeOutputAndExitStatus() throws {
        let rig = try makeRig()
        defer { rig.server.stop() }
        let task = task("echo hello-from-run; echo last line here; exit 3")
        rig.send(.save(task))
        #expect(waitUntil { rig.inbox.state?.tasks.first?.nextRunAt != nil })
        rig.send(.runNow(taskID: task.id))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .failed })
        let run = try #require(rig.inbox.run(of: task.id))
        #expect(run.exitStatus == 3)
        #expect(run.summary == "last line here", "summary: \(run.summary ?? "nil")")
        #expect(run.trigger == .manual)
        #expect(!run.isSeen)

        let request = UUID()
        rig.send(.output(requestID: request, runID: run.id))
        #expect(waitUntil { rig.inbox.output(request) != nil })
        let output = try #require(rig.inbox.output(request))
        #expect(output.hasPrefix("Scheduled run · Test task · "))
        #expect(output.contains("$ echo hello-from-run"))
        #expect(output.contains("hello-from-run\nlast line here"))
        #expect(output.contains("Exited 3 · "))

        rig.send(.markSeen(runIDs: [run.id]))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.isSeen == true })
        // The session is gone once the run ended.
        #expect(waitUntil { rig.server.sessionCount == 0 })

        // Kept across a restart of the server.
        rig.server.stop()
        let again = NemsServer(socketPath: rig.socket + "2", scheduledDirectory: rig.base.appending(path: "scheduled"), shell: "/bin/sh")
        try again.start()
        defer { again.stop() }
        let restarted = Rig(server: again, app: FrameConnection(fd: try UnixSocket.connect(path: rig.socket + "2"), queue: DispatchQueue(label: "test.scheduler.again")), inbox: Inbox(), socket: rig.socket + "2", base: rig.base)
        let inbox = restarted.inbox
        restarted.app.onFrame = { inbox.receive($0) }
        restarted.app.start()
        restarted.send(.subscribe)
        #expect(waitUntil { restarted.inbox.state?.runs.first?.id == run.id })
        #expect(restarted.inbox.state?.tasks.first?.id == task.id)
    }

    @Test func aRunNeverStartsTwiceAndCanBeStopped() throws {
        let rig = try makeRig()
        defer { rig.server.stop() }
        let task = task("sleep 30")
        rig.send(.save(task))
        rig.send(.runNow(taskID: task.id))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .running })
        rig.send(.runNow(taskID: task.id))
        #expect(waitUntil { rig.inbox.state?.runs.contains { $0.outcome == .skipped } == true })
        #expect(rig.inbox.state?.runs.first { $0.outcome == .skipped }?.summary == "Skipped: the previous run was still going")

        let running = try #require(rig.inbox.state?.runs.first { $0.outcome == .running })
        rig.send(.stop(runID: running.id))
        #expect(waitUntil { rig.inbox.state?.runs.first { $0.id == running.id }?.outcome == .stopped })
        #expect(rig.inbox.state?.runs.first { $0.id == running.id }?.summary == "Stopped by you")
    }

    @Test func aQuestionWaitsForTheUser() throws {
        let rig = try makeRig()
        defer { rig.server.stop() }
        let task = task("sleep 30", ifAsks: .wait(minutes: 30))
        rig.send(.save(task))
        rig.send(.runNow(taskID: task.id))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .running })
        let run = try #require(rig.inbox.run(of: task.id))

        // What `nems approvals` sends from inside the run.
        let (agent, agentInbox) = try rig.connect()
        let request = UUID()
        agent.send(ClientMessage.scheduler(.ask(requestID: request, runID: run.id, tool: "Bash", detail: "$ rm -rf build")))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .needsYou })
        #expect(rig.inbox.run(of: task.id)?.question == "Bash: $ rm -rf build")
        #expect(rig.inbox.all.contains { if case .notify(let notified) = $0 { notified.id == run.id } else { false } })

        rig.send(.answer(runID: run.id, allow: true))
        #expect(waitUntil { agentInbox.approval(request) != nil })
        #expect(agentInbox.approval(request)?.0 == true)
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .running })
        rig.send(.stop(runID: run.id))
    }

    @Test func aTaskThatStopsWhenItAsksDoesSo() throws {
        let rig = try makeRig()
        defer { rig.server.stop() }
        let task = task("sleep 30", ifAsks: .stop)
        rig.send(.save(task))
        rig.send(.runNow(taskID: task.id))
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .running })
        let run = try #require(rig.inbox.run(of: task.id))
        let (agent, agentInbox) = try rig.connect()
        let request = UUID()
        agent.send(ClientMessage.scheduler(.ask(requestID: request, runID: run.id, tool: "Bash", detail: "$ git push")))
        #expect(waitUntil { agentInbox.approval(request) != nil })
        #expect(agentInbox.approval(request)?.0 == false)
        #expect(waitUntil { rig.inbox.run(of: task.id)?.outcome == .stopped })
        #expect(rig.inbox.run(of: task.id)?.summary == "Stopped: asked to use Bash: $ git push")
        #expect(rig.inbox.run(of: task.id)?.isSeen == false)
    }
}

@Suite struct RunSummaryTests {
    @Test func theSummaryIsTheLastMeaningfulLine() {
        #expect(Scheduler.summary(of: ["● NEMS-OK", ""]) == "NEMS-OK")
        #expect(Scheduler.summary(of: ["codex", "All 41 tests pass.", "tokens used", "3.555", ""]) == "All 41 tests pass.")
        #expect(Scheduler.summary(of: ["", "  "]) == nil)
    }
}
