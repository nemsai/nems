import AppKit
import GhosttyTerminal
import NemsAgents
import NemsProtocol

/// Reads the screen of every pane running a known agent that doesn't report its own
/// status, and turns herdr-style screen detection into agent status:
///
/// - working, idle and blocked come straight from the agent's manifest;
/// - a working agent that settles back to idle is "done" until you look at its pane;
/// - a bare idle after working must be seen a few times in a row, so a redraw between
///   two steps doesn't count as finished (as in herdr).
final class AgentScreenMonitor {
    static let shared = AgentScreenMonitor()

    private let detector = ScreenDetector.shared
    private var timer: Timer?
    /// Consecutive plain-idle reads seen while the published state is still working.
    private var pendingIdleReads: [UUID: Int] = [:]
    /// Panes looked at once; the first look records what is already on screen without
    /// alerting, so relaunching Nems doesn't replay old questions.
    private var scanned: Set<UUID> = []
    /// Consecutive reads that say "needs you" (or show the same new question) before it is published.
    private var pendingBlockedReads: [UUID: Int] = [:]
    private var pendingQuestions: [UUID: (question: String, reads: Int)] = [:]
    private var missingQuestionReads: [UUID: Int] = [:]
    private static let idleConfirmations = 3
    private static let blockedConfirmations = 2
    /// After a keystroke in a pane, how long no question is read from its screen.
    private static let typingQuietTime: TimeInterval = 4
    /// How long after a resize the screen is left alone while the program redraws.
    private static let resizeSettleTime: TimeInterval = 1

    /// Whether the user is looking at a pane right now; set by the app model.
    var isPaneOnScreen: ((UUID) -> Bool)?

    func start() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
            MainActor.assumeIsolated { AgentScreenMonitor.shared.scan() }
        }
    }

    /// What a pane showed at one look: the input of the detection.
    private nonisolated struct Screen: Equatable, Sendable {
        var agent: String
        var text: String
        var title: String
        var progress: String
        /// The agent reports itself; only the question is read from its screen.
        var isReported: Bool
    }

    /// What the detection made of a screen.
    private nonisolated struct Reading: Sendable {
        var detection: ScreenDetection?
        var question: String?
    }

    /// The last screen looked at per pane and what it read as. Unchanged screens are not
    /// read again: with many agents the regex rules are the expensive part.
    private var lastScreens: [UUID: Screen] = [:]
    private var lastReadings: [UUID: Reading] = [:]
    /// A look is in progress off the main thread; ticks meanwhile are skipped.
    private var isScanning = false

    private func scan() {
        guard !isScanning else { return }
        let registry = TerminalRegistry.shared
        // Reading a screen needs the main thread, but is cheap; matching the rules
        // against it is not, so that happens in the background.
        var screens: [UUID: Screen] = [:]
        for (id, terminal) in registry.terminals {
            let reported = registry.serverStatuses[id]
            guard let agent = registry.detectedAgents[id] ?? reported?.app, terminal.exitStatus == nil else {
                // The agent quit: drop what only made sense while it ran; done stays until seen.
                if let status = registry.screenStatuses[id], status.state != .done || isSeen(id) {
                    registry.setScreenStatus(nil, for: id)
                }
                registry.setQuestion(nil, for: id)
                pendingIdleReads[id] = nil
                lastScreens[id] = nil
                lastReadings[id] = nil
                continue
            }
            // Right after a resize (e.g. the pane just moved on screen) the program is still
            // redrawing; a half-drawn screen can look like a prompt. Keep the current state.
            if let resized = terminal.lastResizeAt, Date().timeIntervalSince(resized) < Self.resizeSettleTime {
                continue
            }
            // Not attached yet (panes off screen attach in turn), or its recent output is
            // still being replayed: the screen isn't what the program shows yet.
            if terminal.attachState != .attached || terminal.session.pendingOutputByteCount > 0 {
                continue
            }
            screens[id] = Screen(
                agent: agent,
                text: terminal.session.readViewportText() ?? "",
                title: terminal.rawTitle,
                progress: terminal.progressReport,
                isReported: reported != nil
            )
        }
        var readings: [UUID: Reading] = [:]
        var changed: [UUID: Screen] = [:]
        for (id, screen) in screens {
            if lastScreens[id] == screen, let reading = lastReadings[id] {
                readings[id] = reading
            } else {
                changed[id] = screen
            }
        }
        guard !changed.isEmpty else {
            apply(screens, readings)
            return
        }
        isScanning = true
        let detector = detector
        Task {
            let fresh = await Task.detached(priority: .utility) {
                changed.mapValues { screen in
                    Reading(
                        detection: screen.isReported ? nil : detector.detect(agent: screen.agent, screen: screen.text, title: screen.title, progress: screen.progress),
                        question: PendingQuestion.find(in: screen.text)
                    )
                }
            }.value
            isScanning = false
            for (id, reading) in fresh {
                lastScreens[id] = changed[id]
                lastReadings[id] = reading
                readings[id] = reading
            }
            apply(screens, readings)
        }
    }

    /// Turns what was read from each screen into agent status and questions.
    private func apply(_ screens: [UUID: Screen], _ readings: [UUID: Reading]) {
        let registry = TerminalRegistry.shared
        for (id, screen) in screens {
            // The pane closed, or its agent quit, while the screens were read.
            guard let terminal = registry.terminals[id], terminal.exitStatus == nil,
                  let reading = readings[id] else { continue }
            let reported = registry.serverStatuses[id]
            var next: AgentStatus?
            if reported != nil {
                // An agent that reports itself (OSC 7501) is the authority on its state.
                if registry.screenStatuses[id] != nil { registry.setScreenStatus(nil, for: id) }
            } else if let detection = reading.detection {
                next = nextStatus(for: id, agent: screen.agent, detection: detection, current: registry.screenStatuses[id])
            }
            // At rest, a question at the end of the agent's last message means it waits for
            // you. It is recorded before the new state, so finishing with a question goes
            // straight from working to "needs you" (one alert, not "done" first).
            // Only a guess from the screen, so only for agents that don't say themselves
            // when they wait (Claude Code reports "blocked"), and not while the user types:
            // then they are answering already, and their own words are on screen.
            let base = reported ?? next ?? registry.screenStatuses[id]
            let isTyping = terminal.lastInputAt.map { Date().timeIntervalSince($0) < Self.typingQuietTime } ?? false
            let atRest = reported == nil && !isTyping && (base?.state == .done || base?.state == .idle)
            // Until the pane is attached and shows something, every look counts as the first.
            let isFirstLook = terminal.attachState == .attached && !screen.text.isEmpty ? scanned.insert(id).inserted : true
            let question = confirmedQuestion(atRest ? reading.question : nil, for: id, current: registry.questions[id], agentResumed: !atRest)
            registry.setQuestion(question, for: id, silently: isFirstLook)
            if let next { registry.setScreenStatus(next, for: id, silently: isFirstLook) }
        }
    }

    /// The status to publish, or nil to keep the current one.
    private func nextStatus(for id: UUID, agent: String, detection: ScreenDetection, current: AgentStatus?) -> AgentStatus? {
        if detection.state == .unknown || detection.skipsStateUpdate {
            return current == nil ? status(agent, .idle, since: nil) : nil
        }
        let wasActive = current?.state == .working || current?.state == .blocked
        var state: AgentState
        switch detection.state {
        case .working:
            pendingBlockedReads[id] = nil
            state = .working
        case .blocked:
            // A prompt must still be there on the next look before it counts.
            if current?.state != .blocked {
                let reads = (pendingBlockedReads[id] ?? 0) + 1
                pendingBlockedReads[id] = reads
                guard reads >= Self.blockedConfirmations else { return nil }
            }
            state = .blocked
        default:
            pendingBlockedReads[id] = nil
            // Leaving a prompt needs the same confirmation: once a Codex question is
            // answered, its screen can look idle for a moment before "Working" is back.
            if (current?.state == .working && !detection.visibleIdle) || current?.state == .blocked {
                let reads = (pendingIdleReads[id] ?? 0) + 1
                pendingIdleReads[id] = reads
                guard reads >= Self.idleConfirmations else { return nil }
            }
            // Finished work stays "done" until the user looks at the pane.
            if wasActive || current?.state == .done {
                state = isSeen(id) ? .idle : .done
            } else {
                state = .idle
            }
        }
        // Anything decided here ends pending confirmations.
        pendingIdleReads[id] = nil
        pendingBlockedReads[id] = nil
        guard current?.state != state || current?.app != agent else { return nil }
        return status(agent, state, since: current?.state == state ? current?.since : nil)
    }

    /// A question changes only when two looks in a row agree, so a redraw can neither
    /// raise one nor briefly hide one. An agent that starts working again drops it at once.
    private func confirmedQuestion(_ found: String?, for id: UUID, current: String?, agentResumed: Bool) -> String? {
        guard let found else {
            pendingQuestions[id] = nil
            guard current != nil, !agentResumed else { missingQuestionReads[id] = nil; return nil }
            let misses = (missingQuestionReads[id] ?? 0) + 1
            missingQuestionReads[id] = misses
            guard misses >= Self.blockedConfirmations else { return current }
            missingQuestionReads[id] = nil
            return nil
        }
        missingQuestionReads[id] = nil
        if found == current { return found }
        let reads = pendingQuestions[id]?.question == found ? (pendingQuestions[id]?.reads ?? 0) + 1 : 1
        pendingQuestions[id] = (found, reads)
        guard reads >= Self.blockedConfirmations else { return current }
        pendingQuestions[id] = nil
        return found
    }

    private func status(_ agent: String, _ state: AgentState, since: Date?) -> AgentStatus {
        AgentStatus(agent: AgentCatalog.displayName(for: agent), app: agent, state: state, since: since ?? Date())
    }

    private func isSeen(_ id: UUID) -> Bool {
        NSApp.isActive && (isPaneOnScreen?(id) ?? false)
    }
}
