import NemsProtocol
import SwiftUI

extension ScheduledTaskDraft {
    /// A new task in the folder of a workspace's first tab.
    @MainActor static func forWorkspace(_ workspace: Workspace?, model: AppModel) -> ScheduledTaskDraft {
        var draft = ScheduledTaskDraft()
        draft.workspaceID = workspace?.id
        draft.directory = workspace.map(model.folder(ofWorkspace:)) ?? ""
        return draft
    }
}

/// The New scheduled task sheet (and Edit).
struct ScheduledTaskEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ScheduledTaskDraft
    @State private var scheduled = ScheduledTasks.shared
    @State private var testStarted = false

    init(draft: ScheduledTaskDraft) {
        _draft = State(initialValue: draft)
    }

    static let agents = ["claude", "codex", "gemini", "grok", "opencode"]

    static func agentName(_ id: String) -> String {
        switch id {
        case "claude": "Claude Code"
        case "codex": "Codex"
        case "gemini": "Gemini CLI"
        case "grok": "Grok"
        case "opencode": "OpenCode"
        default: id
        }
    }

    static func sleepLabel(_ policy: ScheduledTask.SleepPolicy, canWake: Bool = true) -> String {
        switch policy {
        case .wake: canWake ? "Wake it up to run" : "Wake it up to run (runs on wake until the helper is installed)"
        case .runOnWake: "Run when the Mac wakes"
        case .skip: "Skip that run"
        }
    }

    static func askLabel(_ policy: ScheduledTask.AskPolicy) -> String {
        switch policy {
        case .wait(let minutes): "Notify me and wait up to \(minutesText(minutes))"
        case .rulesOnly: "Follow my approval rules only"
        case .stop: "Stop the run"
        }
    }

    static func minutesText(_ minutes: Int) -> String {
        minutes >= 60 && minutes % 60 == 0 ? (minutes == 60 ? "1 hour" : "\(minutes / 60) hours") : "\(minutes) min"
    }

    static func notifyLabel(_ policy: ScheduledTask.NotifyPolicy) -> String {
        switch policy {
        case .failureOrNeedsYou: "Only when it fails or needs me"
        case .always: "After every run"
        case .never: "Never"
        }
    }

    private var workspace: Workspace? {
        draft.workspaceID.flatMap { id in model.state.workspaces.first { $0.id == id } }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(draft.isExisting ? "Edit scheduled task" : "New scheduled task")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Runs in the background. Every run's output is kept so you can look back.")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    form
                }
                .padding(EdgeInsets(top: 22, leading: 24, bottom: 18, trailing: 24))
            }
            Divider().overlay(Theme.border)
            footer
                .padding(.horizontal, 24)
                .padding(.vertical, 14)
        }
        .frame(width: 780)
        .frame(minHeight: 560, idealHeight: 720)
        .background(Theme.windowBackground)
        .onAppear {
            if draft.directory.isEmpty, let workspace = model.selectedWorkspace {
                draft.workspaceID = workspace.id
                draft.directory = model.folder(ofWorkspace: workspace)
            }
        }
    }

    // MARK: - Form

    private var form: some View {
        // Plain stacks, not a Grid: controls in the Grid didn't redraw when the draft changed
        // (Agent/Command, the workspace picker) until focus moved. Labels have a fixed width.
        VStack(alignment: .leading, spacing: 14) {
            row("Name") {
                TextField("Morning dependency check", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
            }
            row("Run") {
                Picker("Run", selection: $draft.isAgent) {
                    Text("Agent").tag(true)
                    Text("Command").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            if draft.isAgent {
                row("Agent") {
                    Picker("Agent", selection: $draft.agent) {
                        ForEach(Self.agents, id: \.self) { id in
                            Text(Self.agentName(id)).tag(id)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if !draft.suggestions.isEmpty {
                row(draft.isAgent ? "From this pane" : "Recent") {
                    SuggestionList(draft: $draft)
                }
            }
            row(draft.isAgent ? "Prompt" : "Command") {
                VStack(alignment: .leading, spacing: 6) {
                    if draft.isAgent {
                        // Grows with the prompt, from three lines to about fifteen, then scrolls.
                        // The hidden copy of the text sets the height.
                        Text(draft.prompt + "\n")
                            .font(.system(size: 13))
                            .padding(.horizontal, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .hidden()
                            .overlay {
                                TextEditor(text: $draft.prompt)
                                    .font(.system(size: 13))
                                    .scrollContentBackground(.hidden)
                            }
                            .padding(6)
                            .frame(minHeight: 76, maxHeight: 300)
                            .fixedSize(horizontal: false, vertical: true)
                            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 7))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border))
                        note("Each run starts a fresh \(Self.agentName(draft.agent)) session in this folder, so the prompt must make sense on its own. Tip: a pane's menu has “Schedule a Prompt…”, which fills this in from what you typed there.")
                    } else {
                        TextField("swift test 2>&1 | tail -40", text: $draft.command, axis: .vertical)
                            .font(Theme.mono)
                            .textFieldStyle(.roundedBorder)
                            .lineLimit(1...4)
                        note("Runs in your login shell, in this folder. Exit status 0 counts as success.")
                    }
                }
            }
            row("In") {
                HStack(spacing: 8) {
                    // A plain picker: the custom Menu with a badge label didn't respond in this sheet.
                    // Picking a workspace puts its first tab's folder in the field.
                    Picker("Workspace", selection: Binding(
                        get: { draft.workspaceID },
                        set: { id in
                            draft.workspaceID = id
                            if let picked = model.state.workspaces.first(where: { $0.id == id }) {
                                draft.directory = model.folder(ofWorkspace: picked)
                            }
                        }
                    )) {
                        if workspace == nil { Text("Choose a workspace").tag(UUID?.none) }
                        ForEach(model.state.workspaces) { workspace in
                            Text(workspace.name).tag(Optional(workspace.id))
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    TextField("Folder", text: $draft.directory)
                        .font(Theme.mono)
                        .textFieldStyle(.roundedBorder)
                        .frame(minWidth: 220)
                    Button("Choose…") { chooseFolder() }
                }
            }
            Divider()
            row("When") { WhenFields(draft: $draft) }
            row("If asleep") {
                VStack(alignment: .leading, spacing: 5) {
                    Picker("If asleep", selection: $draft.ifAsleep) {
                        Text("Run when the Mac wakes").tag(ScheduledTask.SleepPolicy.runOnWake)
                        Text("Skip that run").tag(ScheduledTask.SleepPolicy.skip)
                    }
                    .labelsHidden()
                    .fixedSize()
                    note("Keeps the Mac awake while it runs. Nems itself must be running (it can be without a window).")
                }
            }
            if draft.isAgent {
                row("If it asks you") {
                    VStack(alignment: .leading, spacing: 5) {
                        if draft.agent == "claude" {
                            Picker("If it asks you", selection: $draft.ifAsks) {
                                ForEach([10, 30, 60, 120], id: \.self) { minutes in
                                    Text("Notify me and wait up to \(Self.minutesText(minutes))").tag(ScheduledTask.AskPolicy.wait(minutes: minutes))
                                }
                                Text("Follow my approval rules only").tag(ScheduledTask.AskPolicy.rulesOnly)
                                Text("Stop the run").tag(ScheduledTask.AskPolicy.stop)
                            }
                            .labelsHidden()
                            .fixedSize()
                            note(askNote)
                        } else {
                            note("\(Self.agentName(draft.agent)) runs with its own approval settings and can't stop to ask during a scheduled run.")
                        }
                    }
                }
            }
            row("Notify") {
                Picker("Notify", selection: $draft.notify) {
                    ForEach(ScheduledTask.NotifyPolicy.allCases, id: \.self) { policy in
                        Text(Self.notifyLabel(policy)).tag(policy)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
        }
    }

    private var askNote: String {
        switch draft.ifAsks {
        case .wait: "Anything your Claude Code approval rules don't allow is asked on your Mac (and your iPhone, with Nems Pro). No answer in time stops the run."
        case .rulesOnly: "Anything your Claude Code approval rules don't allow is refused, and the agent carries on without it."
        case .stop: "The run stops the moment it needs something your approval rules don't allow."
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(Theme.textPrimary)
                .frame(width: 110, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func note(_ text: String, color: Color = Theme.textSecondary) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var footer: some View {
        HStack {
            Button("Test run now") {
                scheduled.testRun(draft.task(workspaceName: workspace?.name ?? (draft.directory as NSString).lastPathComponent))
                testStarted = true
            }
            .disabled(draft.action.text.isEmpty || draft.directory.isEmpty)
            .help("Runs it once now, as it is; the run shows under the task")
            if testStarted {
                Text("Started. Its output shows under the task.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.textSecondary)
            } else if let problem = draft.problem {
                Text(problem)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.alertText)
            }
            Spacer()
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button(draft.isExisting ? "Save" : "Schedule") { save() }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(Theme.textPrimary)
                .disabled(draft.problem != nil)
        }
    }

    private func save() {
        guard draft.problem == nil else { return }
        let task = draft.task(workspaceName: workspace?.name ?? (draft.directory as NSString).lastPathComponent)
        if !draft.isExisting {
            Analytics.track("scheduled_task_created", ["kind": task.action.isAgent ? "agent" : "command"])
        }
        scheduled.save(task)
        dismiss()
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if !draft.directory.isEmpty { panel.directoryURL = URL(fileURLWithPath: (draft.directory as NSString).expandingTildeInPath) }
        if panel.runModal() == .OK, let url = panel.url { draft.directory = url.path }
    }
}

/// The prompts (or commands) typed in the pane it was started from, newest first.
private struct SuggestionList: View {
    @Binding var draft: ScheduledTaskDraft

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(draft.suggestions.prefix(5)) { suggestion in
                let isChosen = (draft.isAgent ? draft.prompt : draft.command) == suggestion.text
                Button {
                    if draft.isAgent { draft.prompt = suggestion.text } else { draft.command = suggestion.text }
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: isChosen ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 12))
                            .foregroundStyle(isChosen ? Theme.textPrimary : Theme.textSecondary)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(suggestion.text)
                                .font(draft.isAgent ? .system(size: 12.5) : Theme.mono)
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            if let at = suggestion.at {
                                Text(ScheduledTasks.runWhen(at) + (suggestion.id == draft.suggestions.first?.id ? " · latest" : ""))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(isChosen ? Theme.chip : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.border))
    }
}

/// Once (a date and time) or Repeat (days, every few hours, monthly, or a cron line),
/// with the next run spelled out.
private struct WhenFields: View {
    @Binding var draft: ScheduledTaskDraft

    private var time: Binding<Date> {
        Binding(
            get: { Calendar.current.date(bySettingHour: draft.hour, minute: draft.minute, second: 0, of: Date()) ?? Date() },
            set: { date in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
                draft.hour = parts.hour ?? 0
                draft.minute = parts.minute ?? 0
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("When", selection: $draft.isOnce) {
                Text("Once").tag(true)
                Text("Repeat").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            if draft.isOnce {
                DatePicker("At", selection: $draft.onceAt, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                    .labelsHidden()
                    .fixedSize()
                Toggle("Keep the task after it runs", isOn: $draft.isPinned)
                    .font(.system(size: 12.5))
            } else {
                HStack(spacing: 8) {
                    Picker("Repeat", selection: $draft.repeatMode) {
                        ForEach(ScheduledTaskDraft.RepeatMode.allCases) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    switch draft.repeatMode {
                    case .days:
                        DayButtons(weekdays: $draft.weekdays)
                        Text("at").foregroundStyle(Theme.textSecondary)
                        timeField
                    case .hours:
                        Stepper("Every \(draft.everyHours) hour\(draft.everyHours == 1 ? "" : "s")", value: $draft.everyHours, in: 1...12)
                            .fixedSize()
                        Text("at minute").foregroundStyle(Theme.textSecondary)
                        Picker("Minute", selection: $draft.minute) {
                            ForEach([0, 5, 10, 15, 20, 30, 45], id: \.self) { Text(String(format: ":%02d", $0)).tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    case .monthly:
                        Text("on day").foregroundStyle(Theme.textSecondary)
                        Picker("Day", selection: $draft.monthDay) {
                            ForEach(1...31, id: \.self) { Text("\($0)").tag($0) }
                        }
                        .labelsHidden()
                        .fixedSize()
                        Text("at").foregroundStyle(Theme.textSecondary)
                        timeField
                    case .cron:
                        TextField("0 9 * * 1-5", text: $draft.cron)
                            .font(Theme.mono)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                    }
                }
            }
            summary
        }
    }

    private var timeField: some View {
        DatePicker("Time", selection: time, displayedComponents: .hourAndMinute)
            .labelsHidden()
            .fixedSize()
    }

    @ViewBuilder private var summary: some View {
        let schedule = draft.schedule
        if let next = schedule.nextDate(after: Date()) {
            let what = draft.isOnce ? "Runs once" : "Runs " + Self.lowerFirst(schedule.summary())
            (Text("\(what). Next run: \(Schedule.dayAndTime(next)).").foregroundStyle(Theme.done)
                + Text(draft.isOnce ? "" : " Times are in this Mac's time zone (\(TimeZone.current.identifier)).").foregroundStyle(Theme.textSecondary))
                .font(.system(size: 11.5))
                .fixedSize(horizontal: false, vertical: true)
        } else {
            Text(draft.repeatMode == .cron && !draft.isOnce ? "Not a valid cron line: minute hour day-of-month month day-of-week, e.g. 0 9 * * 1-5." : "This would never run.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.alertText)
        }
    }

    static func lowerFirst(_ text: String) -> String {
        // "Weekdays at 09:00" → "every weekday at 09:00" reads better after "Runs".
        if text.hasPrefix("Weekdays") { return "every weekday" + text.dropFirst("Weekdays".count) }
        if text.hasPrefix("Weekends") { return "every weekend day" + text.dropFirst("Weekends".count) }
        if text.hasPrefix("Cron") { return "on " + text }
        return text.prefix(1).lowercased() + text.dropFirst()
    }
}

/// M T W T F S S, Monday first.
private struct DayButtons: View {
    @Binding var weekdays: Set<Int>

    var body: some View {
        HStack(spacing: 4) {
            ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { day in
                let isOn = weekdays.contains(day)
                Button {
                    if isOn { weekdays.remove(day) } else { weekdays.insert(day) }
                } label: {
                    Text(Calendar.current.veryShortWeekdaySymbols[day - 1])
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isOn ? Theme.paneBackground : Theme.textPrimary)
                        .frame(width: 28, height: 28)
                        .background(isOn ? Theme.textPrimary : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isOn ? .clear : Theme.border))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Calendar.current.weekdaySymbols[day - 1])
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}
