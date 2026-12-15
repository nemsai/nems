import Foundation

// Scheduled tasks: an agent's prompt or a plain command, run by the background server at
// set times, whether or not a Nems window is open. Each run's whole output is kept.

/// A task the server runs on a schedule.
public struct ScheduledTask: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var action: Action
    /// The workspace it belongs to, for its name and color; nil when it has none.
    public var workspaceID: UUID?
    public var workspaceName: String
    /// The folder it runs in.
    public var directory: String
    public var schedule: Schedule
    /// Paused tasks keep their runs but don't fire.
    public var isEnabled: Bool
    /// A `once` task stays in the list after its run instead of removing itself.
    public var isPinned: Bool
    public var ifAsleep: SleepPolicy
    public var ifAsks: AskPolicy
    public var notify: NotifyPolicy
    public var createdAt: Date
    /// When it fires next; kept by the server. Nil when it won't fire again (paused, or a
    /// `once` task that ran).
    public var nextRunAt: Date?

    public init(
        id: UUID = UUID(),
        name: String,
        action: Action,
        workspaceID: UUID?,
        workspaceName: String,
        directory: String,
        schedule: Schedule,
        isEnabled: Bool = true,
        isPinned: Bool = false,
        ifAsleep: SleepPolicy = .wake,
        ifAsks: AskPolicy = .wait(minutes: 30),
        notify: NotifyPolicy = .failureOrNeedsYou,
        createdAt: Date = Date(),
        nextRunAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.action = action
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.directory = directory
        self.schedule = schedule
        self.isEnabled = isEnabled
        self.isPinned = isPinned
        self.ifAsleep = ifAsleep
        self.ifAsks = ifAsks
        self.notify = notify
        self.createdAt = createdAt
        self.nextRunAt = nextRunAt
    }

    public enum Action: Codable, Sendable, Equatable {
        /// An agent (catalog id: "claude", "codex", "gemini") on a prompt, non-interactively.
        case agent(agent: String, prompt: String)
        /// A shell command line, run by the login shell.
        case command(String)

        public var isAgent: Bool {
            if case .agent = self { return true }
            return false
        }

        /// The prompt or the command line.
        public var text: String {
            switch self {
            case .agent(_, let prompt): prompt
            case .command(let command): command
            }
        }

        public var agent: String? {
            if case .agent(let agent, _) = self { return agent }
            return nil
        }
    }

    public enum SleepPolicy: String, Codable, Sendable, CaseIterable {
        /// Wake the Mac a minute early (needs the Keep Awake helper); else run on wake.
        case wake
        /// Run as soon as the Mac is awake again.
        case runOnWake
        /// Skip that run, and log it.
        case skip
    }

    public enum AskPolicy: Codable, Sendable, Equatable, Hashable {
        /// Notify the user and wait this long for an answer, then stop the run.
        case wait(minutes: Int)
        /// Only what the agent's own approval rules allow; anything else is refused and the
        /// agent carries on without it.
        case rulesOnly
        /// Stop the run the moment it asks.
        case stop
    }

    public enum NotifyPolicy: String, Codable, Sendable, CaseIterable {
        case failureOrNeedsYou
        case always
        case never
    }
}

// MARK: - Schedule

/// When a task fires. Times are in the Mac's time zone.
public enum Schedule: Codable, Sendable, Equatable {
    case once(Date)
    /// On these weekdays (1 = Sunday … 7 = Saturday, as `Calendar`), at a time of day.
    case days(weekdays: [Int], hour: Int, minute: Int)
    /// Every `hours` hours, counted from midnight, at `minute` past the hour.
    case everyHours(Int, minute: Int)
    /// On a day of the month at a time; months without that day run on their last day.
    case monthly(day: Int, hour: Int, minute: Int)
    /// A cron line: minute hour day-of-month month day-of-week.
    case cron(String)

    public var isOnce: Bool {
        if case .once = self { return true }
        return false
    }

    /// The first time strictly after `date`; nil when there is none (a `once` in the past,
    /// no weekdays, an unreadable cron line).
    public func nextDate(after date: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .once(let when):
            return when > date ? when : nil

        case .days(let weekdays, let hour, let minute):
            let days = Set(weekdays.filter { (1...7).contains($0) })
            guard !days.isEmpty else { return nil }
            let start = calendar.startOfDay(for: date)
            for offset in 0...8 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: start),
                      days.contains(calendar.component(.weekday, from: day)),
                      let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day),
                      candidate > date else { continue }
                return candidate
            }
            return nil

        case .everyHours(let hours, let minute):
            let step = max(1, min(hours, 24))
            let start = calendar.startOfDay(for: date)
            for offset in 0...2 {
                guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
                for hour in stride(from: 0, to: 24, by: step) {
                    guard let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day),
                          candidate > date else { continue }
                    return candidate
                }
            }
            return nil

        case .monthly(let day, let hour, let minute):
            let startOfMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: date)) ?? date
            for offset in 0...13 {
                guard let month = calendar.date(byAdding: .month, value: offset, to: startOfMonth),
                      let days = calendar.range(of: .day, in: .month, for: month),
                      let dayDate = calendar.date(byAdding: .day, value: min(max(day, 1), days.count) - 1, to: month),
                      let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: dayDate),
                      candidate > date else { continue }
                return candidate
            }
            return nil

        case .cron(let line):
            return CronLine(line)?.nextDate(after: date, calendar: calendar)
        }
    }

    /// "Weekdays at 09:00", "Every 4 hours", "Once · Fri 18 Dec, 16:00".
    public func summary(calendar: Calendar = .current) -> String {
        switch self {
        case .once(let date):
            return "Once · " + Self.dayAndTime(date)
        case .days(let weekdays, let hour, let minute):
            let time = Self.time(hour, minute)
            let set = Set(weekdays)
            if set.count == 7 { return "Every day at \(time)" }
            if set == [2, 3, 4, 5, 6] { return "Weekdays at \(time)" }
            if set == [1, 7] { return "Weekends at \(time)" }
            if set.isEmpty { return "No days chosen" }
            let names = calendar.weekdaySymbols
            if set.count == 1, let day = set.first { return "\(names[day - 1])s at \(time)" }
            let short = calendar.shortWeekdaySymbols
            // Monday first, as the day buttons.
            let ordered = [2, 3, 4, 5, 6, 7, 1].filter(set.contains).map { short[$0 - 1] }
            return ordered.joined(separator: ", ") + " at \(time)"
        case .everyHours(let hours, let minute):
            let base = hours <= 1 ? "Every hour" : "Every \(hours) hours"
            return minute == 0 ? base : base + " at :" + String(format: "%02d", minute)
        case .monthly(let day, let hour, let minute):
            return "Monthly on the \(Self.ordinal(day)) at \(Self.time(hour, minute))"
        case .cron(let line):
            return "Cron · " + line.trimmingCharacters(in: .whitespaces)
        }
    }

    public static func time(_ hour: Int, _ minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    /// "Mon 14 Dec, 09:00".
    public static func dayAndTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.setLocalizedDateFormatFromTemplate("EEEdMMM")
        return formatter.string(from: date) + ", " + Self.timeOfDay(date)
    }

    public static func timeOfDay(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        return time(parts.hour ?? 0, parts.minute ?? 0)
    }

    static func ordinal(_ day: Int) -> String {
        let suffix: String
        switch day % 100 {
        case 11, 12, 13: suffix = "th"
        default:
            switch day % 10 {
            case 1: suffix = "st"
            case 2: suffix = "nd"
            case 3: suffix = "rd"
            default: suffix = "th"
            }
        }
        return "\(day)\(suffix)"
    }
}

/// A five-field cron line (minute hour day-of-month month day-of-week), with `*`, lists,
/// ranges and steps, and the usual rule that when both day fields are restricted either
/// one matching is enough. Day-of-week 0 and 7 are Sunday.
public struct CronLine: Sendable, Equatable {
    let minutes: Set<Int>
    let hours: Set<Int>
    let daysOfMonth: Set<Int>
    let months: Set<Int>
    let weekdays: Set<Int>
    let dayOfMonthRestricted: Bool
    let weekdayRestricted: Bool

    public init?(_ line: String) {
        let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
        guard fields.count == 5,
              let minutes = Self.parse(fields[0], 0...59),
              let hours = Self.parse(fields[1], 0...23),
              let days = Self.parse(fields[2], 1...31),
              let months = Self.parse(fields[3], 1...12),
              let weekdays = Self.parse(fields[4], 0...7) else { return nil }
        self.minutes = minutes
        self.hours = hours
        daysOfMonth = days
        self.months = months
        self.weekdays = Set(weekdays.map { $0 == 7 ? 0 : $0 })
        dayOfMonthRestricted = fields[2] != "*"
        weekdayRestricted = fields[4] != "*"
    }

    static func parse(_ field: String, _ range: ClosedRange<Int>) -> Set<Int>? {
        var values: Set<Int> = []
        for part in field.split(separator: ",") {
            let pieces = part.split(separator: "/", maxSplits: 1)
            let step = pieces.count == 2 ? Int(pieces[1]) : 1
            guard let step, step > 0 else { return nil }
            let span: ClosedRange<Int>
            if pieces[0] == "*" {
                span = range
            } else if let dash = pieces[0].firstIndex(of: "-") {
                guard let low = Int(pieces[0][..<dash]), let high = Int(pieces[0][pieces[0].index(after: dash)...]),
                      low <= high, range.contains(low), range.contains(high) else { return nil }
                span = low...high
            } else {
                guard let value = Int(pieces[0]), range.contains(value) else { return nil }
                // "5/15" means from 5 to the end, every 15.
                span = pieces.count == 2 ? value...range.upperBound : value...value
            }
            values.formUnion(stride(from: span.lowerBound, through: span.upperBound, by: step))
        }
        return values.isEmpty ? nil : values
    }

    public func nextDate(after date: Date, calendar: Calendar = .current) -> Date? {
        let start = calendar.startOfDay(for: date)
        // Five years covers every valid line (29 February on a Monday included).
        for offset in 0..<(366 * 5) {
            guard let day = calendar.date(byAdding: .day, value: offset, to: start) else { continue }
            let parts = calendar.dateComponents([.month, .day, .weekday], from: day)
            guard let month = parts.month, months.contains(month),
                  let dayOfMonth = parts.day, let weekday = parts.weekday else { continue }
            let domMatch = daysOfMonth.contains(dayOfMonth)
            let dowMatch = weekdays.contains(weekday - 1)
            let dayMatches = dayOfMonthRestricted && weekdayRestricted ? (domMatch || dowMatch) : (domMatch && dowMatch)
            guard dayMatches else { continue }
            for hour in hours.sorted() {
                for minute in minutes.sorted() {
                    guard let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day),
                          candidate > date else { continue }
                    return candidate
                }
            }
        }
        return nil
    }
}

// MARK: - Runs

/// One run of a task, kept with its output for `retentionDays`.
public struct ScheduledRun: Codable, Sendable, Equatable, Identifiable {
    /// Also the id of its terminal session while it runs.
    public var id: UUID
    public var taskID: UUID
    /// The task's name when it ran, for runs whose task was removed.
    public var taskName: String
    public var trigger: Trigger
    /// The time it was due, for scheduled runs.
    public var scheduledFor: Date?
    public var startedAt: Date
    public var endedAt: Date?
    public var outcome: Outcome
    public var exitStatus: Int32?
    /// The last line it printed, or why it was skipped or stopped.
    public var summary: String?
    /// What it's asking while it waits for the user.
    public var question: String?
    /// The user saw how it ended (in the Scheduled window), so the sidebar's dot goes.
    public var isSeen: Bool

    public init(
        id: UUID = UUID(),
        taskID: UUID,
        taskName: String,
        trigger: Trigger,
        scheduledFor: Date? = nil,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        outcome: Outcome = .running,
        exitStatus: Int32? = nil,
        summary: String? = nil,
        question: String? = nil,
        isSeen: Bool = false
    ) {
        self.id = id
        self.taskID = taskID
        self.taskName = taskName
        self.trigger = trigger
        self.scheduledFor = scheduledFor
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.outcome = outcome
        self.exitStatus = exitStatus
        self.summary = summary
        self.question = question
        self.isSeen = isSeen
    }

    public enum Trigger: String, Codable, Sendable {
        case schedule
        /// Due while the Mac slept or Nems wasn't running; run when it came back.
        case late
        case manual
        /// "Test run now" from the editor.
        case test
    }

    public enum Outcome: String, Codable, Sendable {
        case running
        /// Waiting for the user to allow or refuse something.
        case needsYou
        case succeeded
        case failed
        /// Stopped by the user, or because it asked and the task says to stop.
        case stopped
        /// Never started (still running from before, or the Mac was asleep).
        case skipped

        public var isActive: Bool { self == .running || self == .needsYou }
        /// Worth a red dot until seen.
        public var isBad: Bool { self == .failed || self == .needsYou }
    }

    public var duration: TimeInterval? {
        endedAt.map { $0.timeIntervalSince(startedAt) }
    }

    /// "4m 12s", "0m 41s", "1h 03m".
    public static func durationText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total >= 3600 { return String(format: "%dh %02dm", total / 3600, (total % 3600) / 60) }
        return String(format: "%dm %02ds", total / 60, total % 60)
    }
}

/// Everything the app shows about scheduled tasks.
public struct SchedulerState: Codable, Sendable, Equatable {
    public var tasks: [ScheduledTask]
    /// Newest first, at most `runsPerTaskSent` per task.
    public var runs: [ScheduledRun]
    public var retentionDays: Int
    /// The Keep Awake helper can wake the Mac for a run.
    public var canWakeMac: Bool

    public init(tasks: [ScheduledTask] = [], runs: [ScheduledRun] = [], retentionDays: Int = 30, canWakeMac: Bool = false) {
        self.tasks = tasks
        self.runs = runs
        self.retentionDays = retentionDays
        self.canWakeMac = canWakeMac
    }

    public static let runsPerTaskSent = 100
}

/// From the app to the server.
public enum SchedulerRequest: Codable, Sendable, Equatable {
    /// Send the state now, and again whenever it changes.
    case subscribe
    /// Adds or replaces a task.
    case save(ScheduledTask)
    case delete(taskID: UUID)
    case runNow(taskID: UUID)
    /// Runs a task as edited, saved or not ("Test run now").
    case testRun(ScheduledTask)
    case stop(runID: UUID)
    /// The text a run printed so far; answered with `.output`.
    case output(requestID: UUID, runID: UUID)
    /// Allows or refuses what a run is asking.
    case answer(runID: UUID, allow: Bool)
    case markSeen(runIDs: [UUID])
    case setRetention(days: Int)
    /// From `nems approvals`, run by the agent of a scheduled run: it wants to use a tool
    /// its approval rules don't allow. Answered with `.approval`, maybe much later.
    case ask(requestID: UUID, runID: UUID, tool: String, detail: String)
}

/// From the server to the app (and to `nems approvals`).
public enum SchedulerEvent: Codable, Sendable, Equatable {
    case state(SchedulerState)
    case output(requestID: UUID, runID: UUID, text: String)
    /// A run ended, or started waiting for the user, and the task wants a notification.
    case notify(ScheduledRun)
    case approval(requestID: UUID, allow: Bool, reason: String?)
}
