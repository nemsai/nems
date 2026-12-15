import AppKit
import NemsProtocol
import Observation
import UserNotifications

/// The app's view of scheduled tasks. The server owns them (so they run with no window
/// open); this mirrors its state and sends it the user's changes.
@Observable
final class ScheduledTasks {
    static let shared = ScheduledTasks()

    private(set) var state = SchedulerState()
    /// The server sent its state at least once.
    private(set) var isLoaded = false
    /// The main window shows the Scheduled page in place of the selected tab.
    var isShown = false
    /// What the Scheduled page shows.
    var selectedTaskID: UUID?
    var selectedRunID: UUID?
    /// The New task (or Edit) sheet of the Scheduled page.
    var editor: ScheduledTaskDraft?

    @ObservationIgnored private var outputWaiters: [UUID: CheckedContinuation<String, Never>] = [:]

    // MARK: - Server

    /// The server connected (again): ask for the state.
    func connected() {
        send(.subscribe)
        let days = UserDefaults.standard.integer(forKey: "scheduled.retentionDays")
        if days > 0 { send(.setRetention(days: days)) }
    }

    func handle(_ event: SchedulerEvent) {
        switch event {
        case .state(let state):
            if state != self.state { self.state = state }
            isLoaded = true
            if let id = selectedTaskID, !state.tasks.contains(where: { $0.id == id }), !state.runs.contains(where: { $0.taskID == id }) {
                selectedTaskID = nil
            }
        case .output(let requestID, _, let text):
            outputWaiters.removeValue(forKey: requestID)?.resume(returning: text)
        case .notify(let run):
            ScheduledRunNotifier.shared.post(run)
        case .approval:
            break
        }
    }

    private func send(_ request: SchedulerRequest) {
        ServerClient.shared.send(.scheduler(request))
    }

    // MARK: - What the views read

    /// Tasks in the order they were made.
    var tasks: [ScheduledTask] { state.tasks.sorted { $0.createdAt < $1.createdAt } }

    func task(_ id: UUID) -> ScheduledTask? { state.tasks.first { $0.id == id } }

    /// Newest first.
    func runs(of taskID: UUID) -> [ScheduledRun] { state.runs.filter { $0.taskID == taskID } }

    func run(_ id: UUID) -> ScheduledRun? { state.runs.first { $0.id == id } }

    /// Runs whose task is gone (a `once` task removes itself after its run).
    var orphanRuns: [ScheduledRun] {
        let ids = Set(state.tasks.map(\.id))
        return state.runs.filter { !ids.contains($0.taskID) }
    }

    /// The id the window lists removed tasks' runs under.
    static let removedTasksID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    var activeRuns: [ScheduledRun] { state.runs.filter { $0.outcome.isActive } }

    /// Runs that failed or need the user, not looked at yet: the sidebar's red dot.
    var unseenProblems: [ScheduledRun] { state.runs.filter { !$0.isSeen && ($0.outcome.isBad || $0.outcome == .stopped) } }

    var nextRun: (task: ScheduledTask, at: Date)? {
        state.tasks.compactMap { task in task.isEnabled ? task.nextRunAt.map { (task, $0) } : nil }
            .min { $0.1 < $1.1 }
    }

    /// "1 running · next 02:00", "Next Mon 09:00", "No tasks yet".
    var sidebarSummary: String {
        var parts: [String] = []
        let running = activeRuns.count
        let waiting = activeRuns.filter { $0.outcome == .needsYou }.count
        if waiting > 0 { parts.append("\(waiting) needs you") }
        if running - waiting > 0 { parts.append("\(running - waiting) running") }
        if let next = nextRun {
            parts.append((parts.isEmpty ? "Next " : "next ") + Self.shortWhen(next.at))
        }
        if parts.isEmpty { return state.tasks.isEmpty ? "No tasks yet" : "Nothing scheduled" }
        return parts.joined(separator: " · ")
    }

    /// "02:00" today, "Mon 09:00" within a week, else "18 Dec".
    static func shortWhen(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return Schedule.timeOfDay(date) }
        if date.timeIntervalSinceNow < 6 * 86_400 {
            let day = DateFormatter()
            day.setLocalizedDateFormatFromTemplate("EEE")
            return day.string(from: date) + " " + Schedule.timeOfDay(date)
        }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("dMMM")
        return formatter.string(from: date)
    }

    /// "Today, 09:00", "Thu, 09:00", "Mon 7 Dec, 09:00".
    static func runWhen(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today, " + Schedule.timeOfDay(date) }
        if calendar.isDateInYesterday(date) { return "Yesterday, " + Schedule.timeOfDay(date) }
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate(date.timeIntervalSinceNow > -6 * 86_400 ? "EEE" : "EEEdMMM")
        return formatter.string(from: date) + ", " + Schedule.timeOfDay(date)
    }

    // MARK: - Changes

    func save(_ task: ScheduledTask) {
        send(.save(task))
        selectedTaskID = task.id
    }

    func delete(_ id: UUID) {
        send(.delete(taskID: id))
        if selectedTaskID == id { selectedTaskID = nil }
    }

    func setEnabled(_ enabled: Bool, _ id: UUID) {
        guard var task = task(id) else { return }
        task.isEnabled = enabled
        send(.save(task))
    }

    func runNow(_ id: UUID) {
        send(.runNow(taskID: id))
        Analytics.track("scheduled_task_run_now")
    }

    func testRun(_ task: ScheduledTask) {
        send(.testRun(task))
    }

    func stop(_ runID: UUID) { send(.stop(runID: runID)) }

    func answer(_ runID: UUID, allow: Bool) { send(.answer(runID: runID, allow: allow)) }

    func markSeen(_ runs: [ScheduledRun]) {
        let ids = runs.filter { !$0.isSeen && !$0.outcome.isActive }.map(\.id)
        guard !ids.isEmpty else { return }
        send(.markSeen(runIDs: ids))
    }

    func setRetention(days: Int) {
        UserDefaults.standard.set(days, forKey: "scheduled.retentionDays")
        send(.setRetention(days: days))
    }

    /// What a run printed: all of it once it ended, so far while it runs.
    func output(of runID: UUID) async -> String {
        let requestID = UUID()
        return await withCheckedContinuation { continuation in
            outputWaiters[requestID] = continuation
            send(.output(requestID: requestID, runID: runID))
            // The server answers at once; a lost answer mustn't leave the view waiting.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.outputWaiters.removeValue(forKey: requestID)?.resume(returning: "")
            }
        }
    }

    // MARK: - Opening

    /// Shows the Scheduled page in the main window, with a task (and one of its runs).
    func show(task: UUID? = nil, run: UUID? = nil) {
        if let task { selectedTaskID = task }
        if let run { selectedRunID = run }
        if selectedTaskID == nil { selectedTaskID = tasks.first?.id }
        isShown = true
        NSApp.activate()
        AppModel.shared.openMainWindow?()
    }

    func newTask(_ draft: ScheduledTaskDraft = ScheduledTaskDraft()) {
        editor = draft
        show()
    }
}

/// Notifications about runs: on failure or when one needs you (or after every run, if the
/// task says so). Clicking one opens the run; its buttons answer or run it again.
final class ScheduledRunNotifier {
    static let shared = ScheduledRunNotifier()

    static let failedCategory = "scheduled.failed"
    static let needsYouCategory = "scheduled.needsYou"
    static let doneCategory = "scheduled.done"

    private var registered = false

    /// The categories with their buttons, added to whatever else Nems registered.
    private func registerCategories() async {
        guard !registered else { return }
        registered = true
        let center = UNUserNotificationCenter.current()
        let show = UNNotificationAction(identifier: "show", title: "Show output")
        let again = UNNotificationAction(identifier: "again", title: "Run again")
        let allow = UNNotificationAction(identifier: "allow", title: "Allow")
        let deny = UNNotificationAction(identifier: "deny", title: "Don't allow", options: [.destructive])
        let existing = await center.notificationCategories()
        let ours: Set<UNNotificationCategory> = [
            UNNotificationCategory(identifier: Self.failedCategory, actions: [show, again], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.needsYouCategory, actions: [allow, deny], intentIdentifiers: []),
            UNNotificationCategory(identifier: Self.doneCategory, actions: [show], intentIdentifiers: []),
        ]
        center.setNotificationCategories(existing.filter { !$0.identifier.hasPrefix("scheduled.") }.union(ours))
    }

    func post(_ run: ScheduledRun) {
        let preferences = AppPreferences.shared
        guard preferences.notificationsEnabled, !preferences.doNotDisturb else { return }
        let content = UNMutableNotificationContent()
        switch run.outcome {
        case .needsYou:
            content.title = "\(run.taskName) needs you"
            content.body = run.question.map { "Wants to use \($0)" } ?? "A scheduled run is waiting for you."
            content.categoryIdentifier = Self.needsYouCategory
        case .succeeded:
            content.title = "\(run.taskName) finished"
            content.body = run.summary ?? "Output saved."
            content.categoryIdentifier = Self.doneCategory
        case .stopped:
            content.title = "\(run.taskName) stopped"
            content.body = (run.summary ?? "") + " Output saved."
            content.categoryIdentifier = Self.failedCategory
        default:
            content.title = "\(run.taskName) failed"
            content.body = (run.summary.map { $0 + " · " } ?? "") + "Output saved."
            content.categoryIdentifier = Self.failedCategory
        }
        content.threadIdentifier = "scheduled." + run.taskID.uuidString
        content.userInfo = ["scheduledRun": run.id.uuidString, "scheduledTask": run.taskID.uuidString]
        let request = UNNotificationRequest(identifier: "scheduled.\(run.id.uuidString).\(run.outcome.rawValue)", content: content, trigger: nil)
        Task {
            await registerCategories()
            guard await AgentNotifier.shared.requestAuthorizationIfNeeded() else { return }
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    /// A click on one of its notifications, or on a button.
    func respond(action: String, userInfo: [AnyHashable: Any]) {
        guard let runID = (userInfo["scheduledRun"] as? String).flatMap(UUID.init(uuidString:)) else { return }
        let taskID = (userInfo["scheduledTask"] as? String).flatMap(UUID.init(uuidString:))
        let model = ScheduledTasks.shared
        switch action {
        case "allow": model.answer(runID, allow: true)
        case "deny": model.answer(runID, allow: false)
        case "again": if let taskID { model.runNow(taskID) }
        default: model.show(task: taskID, run: runID)
        }
    }
}

/// The New task sheet's fields, turned into a task on save.
struct ScheduledTaskDraft: Identifiable, Equatable {
    var id = UUID()
    /// Editing a task that exists (its id is `id`).
    var isExisting = false
    var name = ""
    var isAgent = true
    var agent = "claude"
    var prompt = ""
    var command = ""
    var workspaceID: UUID?
    var directory = ""
    var isOnce = false
    var onceAt = Calendar.current.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
    var repeatMode: RepeatMode = .days
    /// 1 = Sunday … 7 = Saturday.
    var weekdays: Set<Int> = [2, 3, 4, 5, 6]
    var hour = 9
    var minute = 0
    var everyHours = 4
    var monthDay = 1
    var cron = "0 9 * * 1-5"
    /// Waking the Mac isn't offered; a task that had it is saved as run-on-wake when edited.
    var ifAsleep: ScheduledTask.SleepPolicy = .runOnWake
    var ifAsks: ScheduledTask.AskPolicy = .wait(minutes: 30)
    var notify: ScheduledTask.NotifyPolicy = .failureOrNeedsYou
    var isEnabled = true
    var isPinned = false
    var createdAt = Date()
    /// Prompts (or commands) from the pane it was started from, newest first.
    var suggestions: [Suggestion] = []

    enum RepeatMode: String, CaseIterable, Identifiable {
        case days, hours, monthly, cron
        var id: String { rawValue }
        var label: String {
            switch self {
            case .days: "On these days"
            case .hours: "Every few hours"
            case .monthly: "Monthly"
            case .cron: "Cron line"
            }
        }
    }

    struct Suggestion: Identifiable, Equatable {
        var id = UUID()
        var text: String
        var at: Date?
    }

    init() {}

    init(_ task: ScheduledTask) {
        id = task.id
        isExisting = true
        name = task.name
        switch task.action {
        case .agent(let agent, let prompt):
            isAgent = true
            self.agent = agent
            self.prompt = prompt
        case .command(let line):
            isAgent = false
            command = line
        }
        workspaceID = task.workspaceID
        directory = task.directory
        switch task.schedule {
        case .once(let date):
            isOnce = true
            onceAt = date
        case .days(let days, let hour, let minute):
            repeatMode = .days
            weekdays = Set(days)
            self.hour = hour
            self.minute = minute
        case .everyHours(let hours, let minute):
            repeatMode = .hours
            everyHours = hours
            self.minute = minute
        case .monthly(let day, let hour, let minute):
            repeatMode = .monthly
            monthDay = day
            self.hour = hour
            self.minute = minute
        case .cron(let line):
            repeatMode = .cron
            cron = line
        }
        ifAsleep = task.ifAsleep == .wake ? .runOnWake : task.ifAsleep
        ifAsks = task.ifAsks
        notify = task.notify
        isEnabled = task.isEnabled
        isPinned = task.isPinned
        createdAt = task.createdAt
    }

    var schedule: Schedule {
        if isOnce { return .once(onceAt) }
        switch repeatMode {
        case .days: return .days(weekdays: weekdays.sorted(), hour: hour, minute: minute)
        case .hours: return .everyHours(everyHours, minute: minute)
        case .monthly: return .monthly(day: monthDay, hour: hour, minute: minute)
        case .cron: return .cron(cron.trimmingCharacters(in: .whitespaces))
        }
    }

    var action: ScheduledTask.Action {
        isAgent ? .agent(agent: agent, prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines))
            : .command(command.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Why it can't be saved yet; nil when it can.
    var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Give it a name." }
        if action.text.isEmpty { return isAgent ? "Write the prompt." : "Write the command." }
        if directory.isEmpty { return "Choose where it runs." }
        if !isOnce, repeatMode == .days, weekdays.isEmpty { return "Pick at least one day." }
        if !isOnce, repeatMode == .cron, CronLine(cron) == nil { return "That cron line isn't valid (minute hour day month weekday)." }
        if schedule.nextDate(after: Date()) == nil { return isOnce ? "Pick a time in the future." : "It would never run." }
        return nil
    }

    func task(workspaceName: String) -> ScheduledTask {
        ScheduledTask(
            id: id,
            name: name.trimmingCharacters(in: .whitespaces),
            action: action,
            workspaceID: workspaceID,
            workspaceName: workspaceName,
            directory: (directory as NSString).expandingTildeInPath,
            schedule: schedule,
            isEnabled: isEnabled,
            isPinned: isPinned,
            ifAsleep: ifAsleep,
            ifAsks: ifAsks,
            notify: notify,
            createdAt: createdAt
        )
    }

}
