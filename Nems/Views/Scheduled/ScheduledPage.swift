import AppKit
import NemsProtocol
import SwiftUI

/// The Scheduled page, in the main window in place of the tabs (the sidebar's Scheduled
/// row is selected): tasks on the left; the chosen task, its runs and a run's output on
/// the right.
struct ScheduledPage: View {
    @Environment(AppModel.self) private var model
    @State private var scheduled = ScheduledTasks.shared
    @State private var filter = ""

    var body: some View {
        VStack(spacing: 0) {
            header
            HStack(spacing: 0) {
                taskList
                    .frame(width: 260)
            Divider().overlay(Theme.border)
            Group {
                if let id = scheduled.selectedTaskID, id == ScheduledTasks.removedTasksID {
                    RemovedTasksDetail()
                } else if let id = scheduled.selectedTaskID, let task = scheduled.task(id) {
                    ScheduledTaskDetail(task: task)
                        .id(task.id)
                } else {
                    emptyDetail
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.windowBackground.opacity(Theme.surfaceOpacity))
        .onExitCommand { scheduled.isShown = false }
        .sheet(item: $scheduled.editor) { draft in
            ScheduledTaskEditor(draft: draft)
                .environment(model)
        }
        .onAppear(perform: selectFirstTask)
        // Opened before the server sent its tasks.
        .onChange(of: scheduled.tasks.first?.id, selectFirstTask)
    }

    /// In the tab bar's place and height, so switching between the two doesn't jump.
    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.system(size: 13))
                .foregroundStyle(Theme.textSecondary)
            Text("Scheduled tasks")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button {
                scheduled.newTask(ScheduledTaskDraft.forWorkspace(model.selectedWorkspace, model: model))
            } label: {
                Label("New task", systemImage: "plus")
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.textPrimary)
            .help("Schedule a prompt or a command")
            Button {
                scheduled.isShown = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Back to the tabs (Esc)")
        }
        .padding(.horizontal, 14)
        .frame(height: TabBarView.barHeight)
        .background(alignment: .bottom) {
            ZStack(alignment: .bottom) {
                Theme.chromeBackground.opacity(Theme.surfaceOpacity)
                Theme.border.frame(height: 1)
            }
        }
    }

    private func selectFirstTask() {
        if scheduled.selectedTaskID == nil { scheduled.selectedTaskID = scheduled.tasks.first?.id }
    }

    private var filteredTasks: [ScheduledTask] {
        let needle = filter.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return scheduled.tasks }
        return scheduled.tasks.filter {
            $0.name.lowercased().contains(needle) || $0.workspaceName.lowercased().contains(needle)
                || $0.action.text.lowercased().contains(needle)
        }
    }

    private var taskList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                TextField("Filter tasks", text: $filter)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
            .padding(.horizontal, 10)
            .padding(.top, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(filteredTasks) { task in
                        ScheduledTaskRow(task: task, isSelected: scheduled.selectedTaskID == task.id)
                            .onTapGesture { scheduled.selectedTaskID = task.id }
                    }
                    if !scheduled.orphanRuns.isEmpty, filter.isEmpty {
                        RemovedTasksRow(isSelected: scheduled.selectedTaskID == ScheduledTasks.removedTasksID)
                            .onTapGesture { scheduled.selectedTaskID = ScheduledTasks.removedTasksID }
                    }
                    if scheduled.isLoaded, scheduled.tasks.isEmpty {
                        Text("Nothing scheduled yet. New task starts one; a pane's menu can fill it in from what you typed there.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(10)
                    }
                }
                .padding(.horizontal, 10)
            }
            .thinScrollIndicator()
        }
        .background(Theme.sidebarTint.opacity(0.7))
    }

    @ViewBuilder private var emptyDetail: some View {
        VStack(spacing: 10) {
            Image(systemName: "clock")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.textSecondary)
            Text(scheduled.isLoaded ? "Run an agent's prompt or a command at set times" : "Connecting to the Nems server…")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            if scheduled.isLoaded {
                Text("Runs happen in the background, with or without a Nems window. Every run's output is kept, and searchable with ⌘⇧F.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
                Button("New task") { scheduled.newTask(ScheduledTaskDraft.forWorkspace(model.selectedWorkspace, model: model)) }
                    .padding(.top, 4)
            } else if model.registry.isServerOutdated {
                Text("The server running now is from an older version of Nems. Quit Nems with Quit + Server, then open it again.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.alertText)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }
        }
    }
}

// MARK: - Task list

/// Status mark of a task: running, needs you, how its last run went, paused or once.
struct ScheduledTaskMark: View {
    let task: ScheduledTask
    let lastRun: ScheduledRun?

    var body: some View {
        Group {
            if lastRun?.outcome == .needsYou {
                Circle().fill(Theme.alert).frame(width: 8, height: 8)
            } else if lastRun?.outcome == .running {
                ProgressView().controlSize(.mini)
            } else if !task.isEnabled {
                Image(systemName: "pause").foregroundStyle(Theme.textSecondary)
            } else if let lastRun, lastRun.outcome != .skipped {
                ScheduledRunMark(outcome: lastRun.outcome)
            } else {
                Image(systemName: "clock").foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 11, weight: .semibold))
        .frame(width: 14, height: 14)
    }
}

struct ScheduledRunMark: View {
    let outcome: ScheduledRun.Outcome

    var body: some View {
        switch outcome {
        case .succeeded: Image(systemName: "checkmark").foregroundStyle(Theme.done)
        case .failed: Image(systemName: "xmark").foregroundStyle(Theme.failure)
        case .stopped: Image(systemName: "stop.fill").foregroundStyle(Theme.textSecondary)
        case .skipped: Image(systemName: "forward.end").foregroundStyle(Theme.textSecondary)
        case .running: ProgressView().controlSize(.mini)
        case .needsYou: Circle().fill(Theme.alert).frame(width: 8, height: 8)
        }
    }
}

/// "★ Agent · Nems" or "▣ Command · Relay".
struct ScheduledKindLabel: View {
    let task: ScheduledTask

    var body: some View {
        HStack(spacing: 4) {
            if let agent = task.action.agent {
                AgentBadge(agent: agent, size: 12)
                Text("Agent").foregroundStyle(Theme.accentText)
            } else {
                Image(systemName: "apple.terminal")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
                Text("Command").foregroundStyle(Theme.textSecondary)
            }
            Text("· \(task.workspaceName)").foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
        }
        .font(.system(size: 11.5))
    }
}

private struct ScheduledTaskRow: View {
    @State private var scheduled = ScheduledTasks.shared
    let task: ScheduledTask
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        let lastRun = scheduled.runs(of: task.id).first { $0.outcome != .skipped } ?? scheduled.runs(of: task.id).first
        HStack(alignment: .top, spacing: 8) {
            ScheduledTaskMark(task: task, lastRun: lastRun)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                ScheduledKindLabel(task: task)
                Text(task.schedule.summary())
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                status(lastRun)
                    .font(.system(size: 11.5))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(isSelected ? Theme.selectedRow.opacity(0.7) : isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu { ScheduledTaskMenu(task: task) }
    }

    @ViewBuilder private func status(_ lastRun: ScheduledRun?) -> some View {
        if let lastRun, lastRun.outcome == .needsYou {
            Text("Needs you").foregroundStyle(Theme.alertText)
        } else if let lastRun, lastRun.outcome == .running {
            HStack(spacing: 3) {
                Text("Running ·")
                ElapsedText(since: lastRun.startedAt)
            }
            .foregroundStyle(Theme.working)
        } else if !task.isEnabled {
            Text(task.schedule.isOnce && task.nextRunAt == nil && lastRun != nil ? "Ran \(ScheduledTasks.shortWhen(lastRun!.startedAt))" : "Paused")
                .foregroundStyle(Theme.textSecondary)
        } else if let lastRun, lastRun.outcome == .failed {
            Text("\(lastRun.summary ?? "Failed") · \(Schedule.timeOfDay(lastRun.endedAt ?? lastRun.startedAt))")
                .foregroundStyle(Theme.failure)
        } else if let next = task.nextRunAt {
            Text(task.schedule.isOnce ? Self.relative(next) : "Next \(ScheduledTasks.shortWhen(next))")
                .foregroundStyle(Theme.textSecondary)
        } else {
            Text("Won't run again").foregroundStyle(Theme.textSecondary)
        }
    }

    /// "In 7 days", "In 3 hours".
    static func relative(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let text = formatter.localizedString(for: date, relativeTo: Date())
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

private struct RemovedTasksRow: View {
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "archivebox")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 2) {
                Text("Removed tasks")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Runs of one-off tasks, and of tasks you removed")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(isSelected ? Theme.selectedRow.opacity(0.7) : isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 8))
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .padding(.top, 8)
    }
}

/// Run now, Edit, Duplicate, Pause, Delete.
struct ScheduledTaskMenu: View {
    @Environment(AppModel.self) private var model
    let task: ScheduledTask

    var body: some View {
        let scheduled = ScheduledTasks.shared
        Button("Run Now") { scheduled.runNow(task.id) }
        Button("Edit…") { scheduled.newTask(ScheduledTaskDraft(task)) }
        Button("Duplicate…") {
            var copy = ScheduledTaskDraft(task)
            copy.id = UUID()
            copy.isExisting = false
            copy.createdAt = Date()
            copy.name = task.name + " copy"
            scheduled.newTask(copy)
        }
        Button(task.isEnabled ? "Pause" : "Resume") { scheduled.setEnabled(!task.isEnabled, task.id) }
            .disabled(task.schedule.isOnce && task.nextRunAt == nil && !task.isEnabled && (task.schedule.nextDate(after: Date()) == nil))
        if task.schedule.isOnce {
            Toggle("Keep After It Runs", isOn: Binding(
                get: { task.isPinned },
                set: { pinned in
                    var updated = task
                    updated.isPinned = pinned
                    scheduled.save(updated)
                }
            ))
        }
        Divider()
        Button("Delete Task", role: .destructive) { scheduled.delete(task.id) }
    }
}

// MARK: - Detail

private struct ScheduledTaskDetail: View {
    @Environment(AppModel.self) private var model
    @State private var scheduled = ScheduledTasks.shared
    let task: ScheduledTask

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(EdgeInsets(top: 18, leading: 22, bottom: 16, trailing: 22))
                .background(Theme.chromeBackground)
            Divider().overlay(Theme.border)
            RunsAndOutput(runs: scheduled.runs(of: task.id), emptyText: task.isEnabled
                          ? "No runs yet. \(task.nextRunAt.map { "The first is \(ScheduledTasks.shortWhen($0))." } ?? "") Run now starts one."
                          : "No runs yet.")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text(task.name)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                Toggle("Enabled", isOn: Binding(
                    get: { task.isEnabled },
                    set: { scheduled.setEnabled($0, task.id) }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.done)
                .labelsHidden()
                .help(task.isEnabled ? "Pause this task" : "Resume this task")
                Spacer()
                Button {
                    scheduled.runNow(task.id)
                } label: {
                    Label("Run now", systemImage: "play")
                }
                .disabled(scheduled.runs(of: task.id).contains { $0.outcome.isActive })
                Button("Edit") { scheduled.newTask(ScheduledTaskDraft(task)) }
                Menu {
                    ScheduledTaskMenu(task: task)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .menuIndicator(.hidden)
                .fixedSize()
            }
            HStack(alignment: .top, spacing: 30) {
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        label("Runs")
                        runsWhat
                    }
                    GridRow {
                        label(task.action.isAgent ? "Prompt" : "Command")
                        Text(task.action.text)
                            .font(task.action.isAgent ? .system(size: 13) : Theme.mono)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(4)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 8) {
                    GridRow {
                        label("When")
                        (Text(task.schedule.summary())
                            + Text(task.nextRunAt.map { " · next \(Schedule.dayAndTime($0))" } ?? (task.isEnabled ? "" : " · paused")).bold())
                            .font(.system(size: 13))
                            .foregroundStyle(Theme.textPrimary)
                    }
                    GridRow {
                        label("If Mac is asleep")
                        value(ScheduledTaskEditor.sleepLabel(task.ifAsleep, canWake: scheduled.state.canWakeMac))
                    }
                    if task.action.agent == "claude" {
                        GridRow {
                            label("If it asks you")
                            value(ScheduledTaskEditor.askLabel(task.ifAsks))
                        }
                    }
                }
                .frame(maxWidth: 420, alignment: .leading)
            }
        }
    }

    private var runsWhat: some View {
        HStack(spacing: 5) {
            if let agent = task.action.agent {
                AgentBadge(agent: agent, size: 14)
                Text(ScheduledTaskEditor.agentName(agent)).bold()
            } else {
                Text("Command").bold()
            }
            Text("in \(task.workspaceName) ·")
            Text((task.directory as NSString).abbreviatingWithTildeInPath)
                .font(Theme.mono)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.textPrimary)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.textSecondary)
            .gridColumnAlignment(.leading)
            .frame(minWidth: 70, alignment: .leading)
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.textPrimary)
    }
}

/// Runs of removed tasks (one-off tasks remove themselves after their run).
private struct RemovedTasksDetail: View {
    @State private var scheduled = ScheduledTasks.shared

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Removed tasks")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
            }
            .padding(EdgeInsets(top: 18, leading: 22, bottom: 16, trailing: 22))
            .background(Theme.chromeBackground)
            Divider().overlay(Theme.border)
            RunsAndOutput(runs: scheduled.orphanRuns, emptyText: "Nothing here.", showsTaskName: true)
        }
    }
}

// MARK: - Runs

private struct RunsAndOutput: View {
    @State private var scheduled = ScheduledTasks.shared
    let runs: [ScheduledRun]
    let emptyText: String
    var showsTaskName = false

    private var selectedRun: ScheduledRun? {
        scheduled.selectedRunID.flatMap { id in runs.first { $0.id == id } } ?? runs.first
    }

    var body: some View {
        HStack(spacing: 0) {
            runList
                .frame(width: 330)
                .background(Theme.sidebarTint.opacity(0.45))
            Divider().overlay(Theme.border)
            if let run = selectedRun {
                RunOutputView(run: run)
                    .id(run.id)
            } else {
                Text(emptyText)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var runList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("Runs")
                Spacer()
                Menu {
                    ForEach([7, 14, 30, 60, 90], id: \.self) { days in
                        Button {
                            scheduled.setRetention(days: days)
                        } label: {
                            if days == scheduled.state.retentionDays {
                                Label("\(days) days", systemImage: "checkmark")
                            } else {
                                Text("\(days) days")
                            }
                        }
                    }
                } label: {
                    Text("kept \(scheduled.state.retentionDays) days")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Theme.textSecondary)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("How long runs and their output are kept")
            }
            .padding(EdgeInsets(top: 14, leading: 14, bottom: 0, trailing: 14))
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(runs) { run in
                        RunRow(run: run, isSelected: run.id == selectedRun?.id, showsTaskName: showsTaskName)
                            .onTapGesture { scheduled.selectedRunID = run.id }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
            .thinScrollIndicator()
        }
    }
}

private struct RunRow: View {
    let run: ScheduledRun
    let isSelected: Bool
    let showsTaskName: Bool
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ScheduledRunMark(outcome: run.outcome)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 14, height: 14)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ScheduledTasks.runWhen(run.scheduledFor ?? run.startedAt))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if run.outcome.isActive {
                        ElapsedText(since: run.startedAt)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.working)
                    } else if let duration = run.duration, run.outcome != .skipped {
                        Text(ScheduledRun.durationText(duration))
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    if run.trigger == .manual || run.trigger == .test || run.trigger == .late {
                        Text(run.trigger == .manual ? "manual" : run.trigger == .test ? "test" : "late")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Theme.chip, in: Capsule())
                    }
                }
                if showsTaskName {
                    Text(run.taskName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                }
                if let line = run.outcome == .needsYou ? run.question.map({ "Waiting for you: \($0)" }) : run.summary {
                    Text(line)
                        .font(.system(size: 12))
                        .foregroundStyle(run.outcome == .needsYou ? Theme.alertText : Theme.textSecondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if !run.isSeen, run.outcome.isBad || run.outcome == .stopped {
                Circle().fill(Theme.alert).frame(width: 6, height: 6).padding(.top, 5)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Theme.paneBackground : isHovered ? Theme.hoverRow : .clear)
        }
        .overlay {
            if isSelected { RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border) }
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }
}

/// A run's output: all of it once it ended, refreshed while it runs.
private struct RunOutputView: View {
    @Environment(AppModel.self) private var model
    @State private var scheduled = ScheduledTasks.shared
    let run: ScheduledRun
    @State private var text = ""
    @State private var lines: [String] = []
    /// Lines left out at the top of a very long output (Copy and Open as tab have them).
    @State private var hiddenLines = 0
    @State private var isLoaded = false

    private static let shownLines = 20_000

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16)
                .frame(height: 46)
            Divider().overlay(Theme.border)
            if run.outcome == .needsYou, let question = run.question {
                QuestionBanner(run: run, question: question)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if hiddenLines > 0 {
                        Text("\(hiddenLines.formatted()) earlier lines aren't shown here. Copy or Open as tab has all of it.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(EdgeInsets(top: 12, leading: 16, bottom: 0, trailing: 16))
                    }
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(color(line, index: index + hiddenLines, count: lines.count + hiddenLines))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(16)
                    if isLoaded, lines.isEmpty {
                        Text(run.outcome == .skipped ? "This run was skipped: \(run.summary ?? "")" : "No output.")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textSecondary)
                            .padding(16)
                    }
                }
                .onChange(of: lines.count) { _, count in
                    // Follows the end while it runs.
                    if run.outcome.isActive, count > 0 { proxy.scrollTo(count - 1, anchor: .bottom) }
                }
            }
            .background(Theme.paneBackground)
        }
        .task(id: run.outcome) {
            scheduled.markSeen([run])
            repeat {
                let fresh = await scheduled.output(of: run.id)
                if fresh != text {
                    text = fresh
                    let all = fresh.isEmpty ? [] : fresh.components(separatedBy: "\n")
                    hiddenLines = max(0, all.count - Self.shownLines)
                    lines = Array(all.suffix(Self.shownLines))
                }
                isLoaded = true
                guard run.outcome.isActive else { break }
                try? await Task.sleep(for: .seconds(1.5))
            } while !Task.isCancelled
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ScheduledRunMark(outcome: run.outcome)
                .font(.system(size: 12, weight: .semibold))
            Text(ScheduledTasks.runWhen(run.scheduledFor ?? run.startedAt))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
            Text(detail)
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
            Spacer()
            if run.outcome.isActive {
                Button {
                    scheduled.stop(run.id)
                } label: {
                    Label("Stop", systemImage: "stop")
                }
            }
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
            .disabled(text.isEmpty)
            Button("Open as tab") { openAsTab() }
                .disabled(run.outcome.isActive || run.outcome == .skipped)
                .help("Opens a tab in the task's folder with this output in it")
        }
    }

    private var detail: String {
        switch run.outcome {
        case .running: return "running"
        case .needsYou: return "waiting for you"
        case .skipped: return "skipped"
        case .stopped: return "stopped after \(ScheduledRun.durationText(run.duration ?? 0))"
        case .succeeded, .failed:
            return "finished in \(ScheduledRun.durationText(run.duration ?? 0))" + (run.exitStatus.map { " · exit \($0)" } ?? "")
        }
    }

    private func color(_ line: String, index: Int, count: Int) -> Color {
        if index < 2 || (index == count - 1 && !run.outcome.isActive) { return Theme.textSecondary }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("✗") { return Theme.failure }
        if trimmed.hasPrefix("●"), trimmed.contains("✓") { return Theme.done }
        return Theme.textPrimary
    }

    /// A tab in the task's folder that prints the saved output, with the shell after it.
    private func openAsTab() {
        let file = NemsPaths.dataDirectory.appending(path: "scheduled/output/\(run.id.uuidString).txt").path
        let task = scheduled.task(run.taskID)
        let quoted = "'" + file.replacingOccurrences(of: "'", with: "'\\''") + "'"
        model.openTab(runningCommand: "cat \(quoted)", in: task?.directory, workspace: task?.workspaceID)
        scheduled.isShown = false
    }
}

/// "Wants to use Bash: $ rm -rf build" with Allow / Don't allow.
private struct QuestionBanner: View {
    let run: ScheduledRun
    let question: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(Theme.alert)
            VStack(alignment: .leading, spacing: 3) {
                Text("It's waiting for you")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text("Wants to use \(question)")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Don't allow") { ScheduledTasks.shared.answer(run.id, allow: false) }
            Button("Allow") { ScheduledTasks.shared.answer(run.id, allow: true) }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
        }
        .padding(12)
        .background(Theme.alertSoft)
        .overlay(alignment: .bottom) { Divider().overlay(Theme.alertBorder) }
    }
}
