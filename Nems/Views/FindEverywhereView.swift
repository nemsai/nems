import SwiftUI
import AppKit
import NemsAgents
import NemsProtocol

/// ⌘⇧F: a panel over the window that searches every session's output and commands, the
/// command history, notes and tasks. ↑↓ move · ↩ jump to the tab while it is open (a command
/// goes on your prompt) · ⇥ next filter · esc close.
struct FindPanel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var find = FindEverywhere.shared
    @State private var selection: String?

    /// A row of the result list.
    private enum Item: Identifiable, Equatable {
        case command(FindEverywhere.CommandHit)
        case session(FindEverywhere.SessionGroup)
        case output(FindEverywhere.SessionGroup, HistoryHit)
        case note(FindEverywhere.NoteHit)
        case task(TaskSummary)
        case epic(TaskEpic)

        var id: String {
            switch self {
            case .command(let command): "c:" + command.id
            case .session(let group): "s:" + group.id.uuidString
            case .output(_, let hit): "o:\(hit.id)"
            case .note(let note): "n:" + note.id.uuidString
            case .task(let task): "t:" + task.id
            case .epic(let epic): "e:" + epic.id
            }
        }
    }

    /// Rows listed per section in "All"; "Show all" opens the category.
    private static let sectionLimit = 4

    private var sections: [(kind: FindEverywhere.Kind, title: String, items: [Item])] {
        let all: [(FindEverywhere.Kind, String, [Item])] = [
            (.commands, "Commands", find.commands.map(Item.command)),
            (.output, "Output", find.outputHits.map { Item.output($0.group, $0.hit) }),
            (.notes, "Notes", find.notes.map(Item.note)),
            (.tasks, "Tasks", find.epics.map(Item.epic) + find.tasks.map(Item.task)),
        ]
        return all
            .filter { find.kind == .everything || find.kind == $0.0 }
            .filter { !$0.2.isEmpty }
            .map { ($0.0, $0.1, $0.2) }
    }

    private func shown(_ section: (kind: FindEverywhere.Kind, title: String, items: [Item])) -> [Item] {
        find.kind == .everything ? Array(section.items.prefix(Self.sectionLimit)) : section.items
    }

    private var visibleItems: [Item] { sections.flatMap(shown) }
    private var selected: Item? { visibleItems.first { $0.id == selection } ?? visibleItems.first }

    var body: some View {
        VStack(spacing: 0) {
            searchLine
            Theme.hairline.frame(height: 1)
            chips
            Theme.hairline.frame(height: 1)
            HStack(spacing: 0) {
                results
                    .frame(maxWidth: .infinity)
                if let item = selected {
                    Theme.hairline.frame(width: 1)
                    preview(item)
                        .frame(width: 360)
                }
            }
            .frame(maxHeight: .infinity)
            Theme.hairline.frame(height: 1)
            footer
        }
        .frame(maxWidth: 1040, maxHeight: 660)
        .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 14))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.22), radius: 30, y: 12)
        .onChange(of: visibleItems.map(\.id)) { _, ids in
            if selection.map({ !ids.contains($0) }) ?? true { selection = ids.first }
            loadPreview()
        }
        .onChange(of: selection) { loadPreview() }
    }

    // MARK: - Search line and chips

    private var searchLine: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
            HistorySearchField(
                text: $find.query,
                placeholder: "Search commands, agent sessions, output, notes and tasks",
                font: .systemFont(ofSize: 17),
                onMove: move,
                onSubmit: { secondary in activate(secondary: secondary) },
                onCancel: { find.dismiss() },
                onFocusLost: {},
                onTab: nextFilter,
                onCopy: { if let item = selected { copy(item) } }
            )
            .frame(height: 24)
            if find.isSearching {
                ProgressView().controlSize(.small)
            } else if !find.query.isEmpty {
                Text(resultLine)
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            }
            KeyChip("esc")
        }
        .padding(.horizontal, 18)
        .frame(height: 54)
    }

    private var resultLine: String {
        let count = find.totalCount
        let label = count == 1 ? "1 result" : "\(count) results"
        guard let elapsed = find.elapsed else { return label }
        return "\(label) · \(max(1, Int((elapsed * 1000).rounded()))) ms"
    }

    private var chips: some View {
        HStack(spacing: 6) {
            ForEach(FindEverywhere.Kind.allCases) { kind in
                Button {
                    find.kind = kind
                } label: {
                    HStack(spacing: 4) {
                        Text(kind.label)
                        if kind != .everything, !find.query.isEmpty {
                            Text("\(count(kind))").foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .font(.system(size: 12, weight: find.kind == kind ? .semibold : .regular))
                    .foregroundStyle(find.kind == kind ? Theme.accentText : Theme.textPrimary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .background(find.kind == kind ? Theme.accentSoft : .clear, in: Capsule())
                    .overlay(Capsule().strokeBorder(find.kind == kind ? Theme.accentBorder : Theme.border))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            Theme.border.frame(width: 1, height: 18).padding(.horizontal, 4)
            if let id = find.workspaceID, let workspace = model.state.workspaces.first(where: { $0.id == id }) {
                HStack(spacing: 6) {
                    WorkspaceBadge(workspace: workspace, size: 15, cornerRadius: 4, fontSize: 9)
                    Text(workspace.name).font(.system(size: 12))
                    Button { find.workspaceID = nil } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.textSecondary)
                    .help("Search every workspace")
                }
                .padding(.leading, 6)
                .padding(.trailing, 9)
                .frame(height: 26)
                .overlay(Capsule().strokeBorder(Theme.border))
            }
            Menu {
                ForEach(FindEverywhere.DateRange.allCases) { range in
                    Button(range.label) { find.dateRange = range }
                }
            } label: {
                dashedChip(find.dateRange.label, trailing: "chevron.down", isActive: find.dateRange != .any)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            Menu {
                Menu("Workspace") {
                    ForEach(model.state.workspaces) { workspace in
                        Button(workspace.name) { find.workspaceID = workspace.id }
                    }
                }
            } label: {
                dashedChip("Filter", leading: "plus", isActive: false)
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            Spacer()
        }
        .padding(.horizontal, 18)
        .frame(height: 46)
    }

    private func dashedChip(_ title: String, leading: String? = nil, trailing: String? = nil, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            if let leading { Image(systemName: leading).font(.system(size: 9, weight: .bold)) }
            Text(title)
            if let trailing { Image(systemName: trailing).font(.system(size: 8, weight: .bold)) }
        }
        .font(.system(size: 12, weight: isActive ? .semibold : .regular))
        .foregroundStyle(isActive ? Theme.accentText : Theme.textSecondary)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .overlay(Capsule().strokeBorder(isActive ? Theme.accentBorder : Theme.border, style: StrokeStyle(lineWidth: 1, dash: isActive ? [] : [3, 2])))
        .contentShape(Capsule())
    }

    private func count(_ kind: FindEverywhere.Kind) -> Int {
        switch kind {
        case .everything: find.totalCount
        case .commands: find.commands.count
        case .output: find.outputHits.count
        case .notes: find.notes.count
        case .tasks: find.epics.count + find.tasks.count
        }
    }


    // MARK: - Results

    @ViewBuilder
    private var results: some View {
        if find.query.trimmingCharacters(in: .whitespaces).isEmpty {
            placeholder(title: "Search everything you ran or saw",
                        detail: "Commands, agent sessions, terminal output, notes and tasks of every workspace. Parts of words and paths match: “redir” finds redirect.ts.")
        } else if visibleItems.isEmpty && !find.isSearching {
            placeholder(title: "No results for “\(find.query)”", detail: "Try fewer words, another filter, or a longer time range.")
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(sections, id: \.kind) { section in
                            Text(section.title.uppercased())
                                .font(.system(size: 10.5, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(Theme.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.top, 14)
                                .padding(.bottom, 4)
                            ForEach(shown(section)) { item in
                                row(item).id(item.id)
                            }
                            if find.kind == .everything, section.items.count > Self.sectionLimit {
                                Button("Show all \(section.items.count) \(section.title.lowercased())") { find.kind = section.kind }
                                    .buttonStyle(.plain)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(Theme.accentText)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
                }
                .thinScrollIndicator()
                .onChange(of: selection) { _, id in
                    if let id { withAnimation(.snappy(duration: 0.15)) { proxy.scrollTo(id) } }
                }
            }
        }
    }

    private func placeholder(title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            MascotView(size: 40, mood: .lookout)
            Text(title).font(.system(size: 14, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func row(_ item: Item) -> some View {
        let isSelected = selected?.id == item.id
        return Button {
            selection = item.id
        } label: {
            HStack(alignment: .top, spacing: 10) {
                icon(item)
                VStack(alignment: .leading, spacing: 2) {
                    rowContent(item)
                }
                Spacer(minLength: 8)
                if let date = date(of: item) {
                    Text(Self.shortDate(date))
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(isSelected ? Theme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isSelected ? Theme.accentBorder : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture(count: 2).onEnded { activate(secondary: false) })
    }

    private func icon(_ item: Item) -> some View {
        let symbol = switch item {
        case .command: "dollarsign"
        case .session: "terminal"
        case .output: "text.alignleft"
        case .note: "doc.text"
        case .task: "checklist"
        case .epic: TaskEpic.icon
        }
        return Image(systemName: symbol)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(width: 24, height: 24)
            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
    }

    @ViewBuilder
    private func rowContent(_ item: Item) -> some View {
        switch item {
        case .session(let group):
            HStack(spacing: 6) {
                Text(AgentCatalog.displayName(for: group.agent ?? "")).font(.system(size: 12.5, weight: .semibold))
                Text("\(group.workspace) › \(group.tab)").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            if let line = group.hits.last {
                Text(highlighted(line.text)).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            }
        case .command(let command):
            Text(highlighted(command.command)).font(.system(size: 12.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 4) {
                Text(command.workspace ?? "")
                if command.count > 1 { Text("· \(command.count)×") }
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
        case .output(let group, let hit):
            Text(highlighted(hit.text)).font(.system(size: 12.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
            Text("\(group.workspace) › \(group.tab)").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        case .note(let note):
            HStack(spacing: 6) {
                Text(highlighted(note.line)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if !note.isArchived {
                    Text("Open tab")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 4))
                }
            }
            Text("\(note.workspace) › \(note.tabTitle)\(note.isArchived ? " · archived" : "")")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        case .task(let task):
            HStack(spacing: 6) {
                Text(task.key).font(.system(size: 11.5, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                Text(highlighted(task.title)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
            HStack(spacing: 6) {
                TaskStatusRing(status: task.status, size: 10)
                Text([TasksModel.shared.project(task.projectID)?.name, task.status.label, task.isBlocked ? "blocked" : task.isReady ? "ready" : nil]
                    .compactMap { $0 }.joined(separator: " · "))
            }
            .font(.system(size: 11))
            .foregroundStyle(Theme.textSecondary)
        case .epic(let epic):
            HStack(spacing: 6) {
                Text("Epic").font(.system(size: 11.5)).foregroundStyle(TaskColors.epicText)
                Text(highlighted(epic.name)).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
            }
            Text([TasksModel.shared.project(epic.projectID)?.name, epic.progressLabel].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private func date(of item: Item) -> Date? {
        switch item {
        case .command(let command): command.lastRun
        case .session(let group): group.latest
        case .output(_, let hit): hit.at
        case .note(let note): note.date
        case .task(let task): task.updatedAt
        case .epic(let epic): epic.updatedAt
        }
    }

    /// "Today, 14:08", "Yesterday, 18:21", "Oct 29".
    private static func shortDate(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today, \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday, \(time)" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    // MARK: - Preview

    private func loadPreview() {
        switch selected {
        case .session(let group)?: if let hit = group.hits.last, find.selected?.id != hit.id { find.open(hit) }
        case .output(_, let hit)?: if find.selected?.id != hit.id { find.open(hit) }
        default: break
        }
    }

    @ViewBuilder
    private func preview(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                previewHeader(item)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            Theme.hairline.frame(height: 1)
            previewBody(item)
                .frame(maxHeight: .infinity, alignment: .top)
            Theme.hairline.frame(height: 1)
            previewActions(item)
                .padding(14)
        }
        .background(Theme.chromeBackground.opacity(0.6))
    }

    @ViewBuilder
    private func previewHeader(_ item: Item) -> some View {
        switch item {
        case .session(let group), .output(let group, _):
            let live = find.isLive(group)
            HStack(spacing: 7) {
                Circle()
                    .fill(live ? statusColor(group.id) : Theme.idle)
                    .frame(width: 8, height: 8)
                Text([group.agent.map(AgentCatalog.displayName(for:)), group.tab].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
            }
            Text([group.workspace, Self.shortDate(group.latest), live ? "still open" : "closed"].joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 3)
        case .command(let command):
            Text("Command").font(.system(size: 13, weight: .semibold))
            Text([command.workspace, command.count > 1 ? "ran \(command.count) times" : "ran once", "last \(Self.shortDate(command.lastRun))"].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 3)
        case .note(let note):
            Text(note.tabTitle).font(.system(size: 13, weight: .semibold))
            Text("\(note.workspace) · \(note.isArchived ? "archived note" : "tab note")")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 3)
        case .task(let task):
            HStack(spacing: 7) {
                TaskStatusRing(status: task.status, size: 12)
                Text("\(task.key) \(task.title)").font(.system(size: 13, weight: .semibold)).lineLimit(2)
            }
            Text([TasksModel.shared.project(task.projectID)?.name, task.status.label, "updated \(Self.shortDate(task.updatedAt))"].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 3)
        case .epic(let epic):
            HStack(spacing: 7) {
                Image(systemName: TaskEpic.icon).foregroundStyle(TaskColors.epicText)
                Text(epic.name).font(.system(size: 13, weight: .semibold)).lineLimit(2)
            }
            Text([TasksModel.shared.project(epic.projectID)?.name, "epic", epic.progressLabel].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textSecondary)
                .padding(.top, 3)
        }
    }

    @ViewBuilder
    private func previewBody(_ item: Item) -> some View {
        switch item {
        case .session, .output:
            if find.replay.isEmpty {
                ProgressView().frame(maxWidth: .infinity).padding(30)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(find.replay) { line in
                                replayLine(line, isMatch: line.id == find.selected?.id)
                                    .id(line.id)
                            }
                        }
                        .padding(.vertical, 10)
                    }
                    .thinScrollIndicator()
                    .onAppear { proxy.scrollTo(find.selected?.id, anchor: .center) }
                    .onChange(of: find.replay) { proxy.scrollTo(find.selected?.id, anchor: .center) }
                }
            }
        case .command(let command):
            Text(highlighted(command.command))
                .font(.system(size: 13, design: .monospaced))
                .textSelection(.enabled)
                .padding(16)
        case .note(let note):
            Text(highlighted(note.line))
                .font(.system(size: 13))
                .textSelection(.enabled)
                .padding(16)
        case .task(let task):
            VStack(alignment: .leading, spacing: 8) {
                if task.isBlocked {
                    TaskChip(icon: "lock", text: "Blocked by \(task.blockedBy.map(\.key).joined(separator: ", "))", style: .blocked)
                }
                Text(highlighted(task.title))
                    .font(.system(size: 13))
                    .textSelection(.enabled)
            }
            .padding(16)
        case .epic(let epic):
            VStack(alignment: .leading, spacing: 10) {
                EpicProgressBar(epic: epic).frame(maxWidth: 240)
                if !epic.description.isEmpty {
                    Text(highlighted(epic.description))
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                }
                ForEach(TasksModel.shared.tasks(inEpic: epic.id).prefix(12)) { task in
                    HStack(spacing: 6) {
                        TaskStatusRing(status: task.status, size: 10)
                        Text(task.key).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.textSecondary)
                        Text(task.title).font(.system(size: 12)).lineLimit(1)
                    }
                }
            }
            .padding(16)
        }
    }

    private func replayLine(_ line: HistoryLine, isMatch: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(line.isCommand ? "❯" : "·")
                .foregroundStyle(line.isCommand ? Theme.accent : Theme.textSecondary.opacity(0.6))
                .fontWeight(.bold)
            Text(isMatch ? highlighted(line.text) : AttributedString(line.text.isEmpty ? " " : line.text))
                .foregroundStyle(isMatch ? Theme.textPrimary : Theme.textSecondary)
                .textSelection(.enabled)
        }
        .font(.system(size: 11.5, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, isMatch ? 5 : 1.5)
        .background(isMatch ? Theme.accentSoft : .clear)
        .overlay(alignment: .leading) {
            if isMatch { Theme.accent.frame(width: 3) }
        }
    }

    @ViewBuilder
    private func previewActions(_ item: Item) -> some View {
        HStack(spacing: 8) {
            switch item {
            case .session(let group), .output(let group, _):
                if find.isLive(group) {
                    primaryButton("Jump to tab", key: "↩") { activate(secondary: false) }
                }
                secondaryButton("Copy", key: "⌘C") { copy(item) }
            case .command:
                primaryButton("Put on prompt", key: "↩") { activate(secondary: false) }
                secondaryButton("Copy", key: "⌘C") { copy(item) }
            case .note:
                primaryButton("Open note", key: "↩") { activate(secondary: false) }
                secondaryButton("Copy", key: "⌘C") { copy(item) }
            case .task:
                primaryButton("Open task", key: "↩") { activate(secondary: false) }
                secondaryButton("Copy key", key: "⌘C") { copy(item) }
            case .epic:
                primaryButton("Open epic", key: "↩") { activate(secondary: false) }
                secondaryButton("Copy name", key: "⌘C") { copy(item) }
            }
        }
    }

    private func primaryButton(_ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12, weight: .semibold))
                Text(key).font(.system(size: 11)).opacity(0.75)
            }
            .foregroundStyle(Theme.paneBackground)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Theme.textPrimary, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
    }

    private func secondaryButton(_ title: String, key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title).font(.system(size: 12))
                Text(key).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
            }
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 14) {
            hint("↑↓", "move")
            hint("↩", "open")
            hint("⌘C", "copy")
            hint("⇥", "next filter")
            Spacer()
            MascotView(size: 15)
            Text(scopeLine)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
        }
        .padding(.horizontal, 18)
        .frame(height: 36)
        .background(Theme.chromeBackground.opacity(0.6))
    }

    private func hint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key).font(.system(size: 11, weight: .medium))
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(Theme.textSecondary)
    }

    private var scopeLine: String {
        let workspaces = find.workspaceID.flatMap { id in model.state.workspaces.first { $0.id == id }?.name }
            ?? (model.state.workspaces.count == 1 ? "1 workspace" : "all \(model.state.workspaces.count) workspaces")
        let days = AppPreferences.shared.searchRetentionDays
        let range = find.dateRange != .any ? find.dateRange.label.lowercased() : days == 0 ? "all time" : "last \(days) days"
        return "Searching \(workspaces), \(range)"
    }

    // MARK: - Actions

    private func move(_ offset: Int) {
        let ids = visibleItems.map(\.id)
        guard !ids.isEmpty else { return }
        let index = selection.flatMap { ids.firstIndex(of: $0) } ?? -1
        selection = ids[min(max(index + offset, 0), ids.count - 1)]
    }

    private func nextFilter() {
        let kinds = FindEverywhere.Kind.allCases
        let index = kinds.firstIndex(of: find.kind) ?? 0
        find.kind = kinds[(index + 1) % kinds.count]
    }

    /// ↩: jump to the tab (only while it is still open) / put the command on the prompt
    /// / open the note.
    private func activate(secondary: Bool) {
        guard let item = selected else { return }
        switch item {
        case .session(let group), .output(let group, _):
            if find.isLive(group) {
                find.dismiss()
                find.jump(to: group.id)
            }
        case .command(let command):
            find.dismiss()
            find.insert(command)
        case .note(let note):
            find.dismiss()
            if note.isArchived {
                openWindow(id: "notes-archive")
            } else {
                model.selectTab(note.id)
                if !model.isNotePanelOpen { model.toggleNotePanel() }
            }
        case .task(let task):
            find.dismiss()
            find.open(task)
        case .epic(let epic):
            find.dismiss()
            find.open(epic)
        }
    }

    private func copy(_ item: Item) {
        let text: String = switch item {
        case .command(let command): command.command
        case .session(let group): group.hits.last?.text ?? ""
        case .output(_, let hit): hit.text
        case .note(let note): note.line
        case .task(let task): task.key
        case .epic(let epic): epic.name
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Helpers

    private func statusColor(_ pane: UUID) -> Color {
        switch model.registry.status(for: pane)?.state {
        case .working?: Theme.working
        case .blocked?: Theme.alert
        case .done?: Theme.done
        default: Theme.idle
        }
    }

    private func highlighted(_ text: String) -> AttributedString {
        var attributed = AttributedString(text)
        for word in find.query.split(separator: " ") where !word.isEmpty {
            var searchRange = attributed.startIndex..<attributed.endIndex
            while let range = attributed[searchRange].range(of: String(word), options: .caseInsensitive) {
                attributed[range].backgroundColor = Theme.accentSoft
                attributed[range].foregroundColor = Theme.accentText
                searchRange = range.upperBound..<attributed.endIndex
            }
        }
        return attributed
    }
}

/// A key in a small bordered box ("esc").
private struct KeyChip: View {
    let key: String
    init(_ key: String) { self.key = key }

    var body: some View {
        Text(key)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.textSecondary)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.border))
    }
}

/// The search panel over the main window, on a dimmed backdrop; a click outside closes it.
struct FindPanelOverlay: View {
    @State private var find = FindEverywhere.shared

    var body: some View {
        if find.isPresented {
            ZStack {
                Color.black.opacity(0.4)
                    .ignoresSafeArea()
                    .onTapGesture { find.dismiss() }
                FindPanel()
                    .padding(.horizontal, 60)
                    .padding(.vertical, 50)
            }
            .transition(.opacity)
        }
    }
}

/// Settings → Find everywhere: how long output is kept.
struct SearchHistorySettingsSection: View {
    @State private var preferences = AppPreferences.shared
    @State private var isConfirmingClear = false

    var body: some View {
        Section {
            Picker("Keep terminal output for", selection: $preferences.searchRetentionDays) {
                Text("30 days").tag(30)
                Text("90 days").tag(90)
                Text("1 year").tag(365)
                Text("Forever").tag(0)
            }
            HStack {
                Spacer()
                Button("Clear Search History…") { isConfirmingClear = true }
            }
        } header: {
            Text("Find everywhere")
        } footer: {
            Text("Nems indexes what your terminals print and the commands you run, on this Mac only, so ⌘⇧F finds them later. Turn it off for a workspace in its settings.")
                .foregroundStyle(.secondary)
        }
        .confirmationDialog("Clear the search history of every session?", isPresented: $isConfirmingClear) {
            Button("Clear Search History", role: .destructive) {
                ServerClient.shared.send(.clearHistory)
            }
        }
    }
}
