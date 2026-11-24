import CoreGraphics
import Foundation
import NemsProtocol
import NemsRemote

/// How long agents waited for you, and how often you answered from a phone, per day
/// (the plan card's "This week", spec 2.5).
///
/// Waiting is the time an agent spends blocked ("needs you"), summed over agents. The
/// part while nobody was using this Mac (no keyboard or mouse for two minutes) counts as
/// "away": sampled every 30 seconds while something waits. Kept for three weeks in
/// `week-stats.json`. Runs on the server's queue.
final class WeekStatsTracker: @unchecked Sendable {
    private struct Day: Codable {
        var waited: TimeInterval = 0
        var away: TimeInterval = 0
        var answers = 0
    }

    private let file: URL
    private let queue: DispatchQueue
    /// "2026-11-13" → that day's numbers.
    private var days: [String: Day]
    /// Blocked agents: pane → since when (or the last time it was counted).
    private var waiting: [UUID: Date] = [:]
    private var isSampling = false
    /// Something changed that the app hasn't seen.
    var onChange: (() -> Void)?

    static let sampleInterval: TimeInterval = 30
    static let awayAfter: TimeInterval = 120
    static let keepDays = 21

    init(directory: URL, queue: DispatchQueue) {
        file = directory.appending(path: "week-stats.json")
        self.queue = queue
        days = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Day].self, from: $0) } ?? [:]
    }

    // MARK: - Counting

    func agentStateChanged(of pane: UUID, to state: AgentState?) {
        if state == .blocked {
            guard waiting[pane] == nil else { return }
            waiting[pane] = Date()
            startSampling()
        } else if waiting[pane] != nil {
            count(pane, until: Date())
            waiting.removeValue(forKey: pane)
            save()
            onChange?()
        }
    }

    /// An answer typed on a paired device.
    func answeredFromDevice() {
        days[Self.key(for: Date()), default: Day()].answers += 1
        save()
        onChange?()
    }

    /// Adds the time since `waiting[pane]` to today, as away when nobody is at the Mac.
    private func count(_ pane: UUID, until now: Date) {
        guard let since = waiting[pane] else { return }
        let seconds = max(0, now.timeIntervalSince(since))
        waiting[pane] = now
        let key = Self.key(for: now)
        days[key, default: Day()].waited += seconds
        if Self.idleSeconds >= Self.awayAfter {
            days[key, default: Day()].away += min(seconds, Self.idleSeconds)
        }
    }

    private func startSampling() {
        guard !isSampling else { return }
        isSampling = true
        queue.asyncAfter(deadline: .now() + Self.sampleInterval) { [weak self] in self?.sample() }
    }

    private func sample() {
        isSampling = false
        guard !waiting.isEmpty else { return }
        let now = Date()
        for pane in waiting.keys { count(pane, until: now) }
        save()
        startSampling()
    }

    /// Seconds since the last keyboard or mouse event on this Mac.
    private static var idleSeconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    // MARK: - Reading

    /// The last 7 days (today last) and the 7 before, counting what's waiting right now.
    var stats: RemoteWeekStats {
        let now = Date()
        var current = days
        let open = waiting.values.reduce(0) { $0 + max(0, now.timeIntervalSince($1)) }
        current[Self.key(for: now), default: Day()].waited += open
        let calendar = Calendar.current
        func day(_ offset: Int) -> Day {
            let date = calendar.date(byAdding: .day, value: -offset, to: now) ?? now
            return current[Self.key(for: date)] ?? Day()
        }
        let week = (0..<7).reversed().map(day)
        let before = (7..<14).map(day)
        return RemoteWeekStats(
            waitedByDay: week.map(\.waited),
            waitedAway: week.reduce(0) { $0 + $1.away },
            waitedLastWeek: before.reduce(0) { $0 + $1.waited },
            answersByDay: week.map(\.answers)
        )
    }

    // MARK: - Storage

    private func save() {
        let cutoff = Self.key(for: Calendar.current.date(byAdding: .day, value: -Self.keepDays, to: Date()) ?? Date())
        days = days.filter { $0.key >= cutoff }
        if let data = try? JSONEncoder().encode(days) { try? data.write(to: file, options: .atomic) }
    }

    private static func key(for date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
