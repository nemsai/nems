import SwiftUI
import NemsProtocol

/// Task colors from the design: blue in progress, purple in review, green done.
enum TaskColors {
    static let review = Color(light: 0x7C3AED, dark: 0xA78BFA)
    static let blockedText = Color(light: 0xC2410C, dark: 0xFDBA74)
    static let blockedSoft = Color(light: 0xFCEBDD, dark: 0x3A2418)
    static let agentText = Color(light: 0x1D4ED8, dark: 0x93C5FD)
    static let agentSoft = Color(light: 0xE6EEFC, dark: 0x1E2A40)
    static let epicText = Color(light: 0x0F766E, dark: 0x5EEAD4)
    static let epicSoft = Color(light: 0xE0F2EF, dark: 0x16302D)

    static func color(_ status: TaskStatus) -> Color {
        switch status {
        case .todo: Theme.idle
        case .inProgress: Theme.working
        case .inReview: review
        case .done: Theme.done
        case .canceled: Theme.idle
        }
    }

    /// A card's surface: tinted blue while it's in progress, so work under way stands out.
    static func cardBackground(_ task: TaskSummary, hovered: Bool) -> Color {
        if task.status == .inProgress { return hovered ? progressSoft.opacity(0.75) : progressSoft }
        return hovered ? Theme.hoverRow : Theme.windowBackground
    }

    /// A card's outline: blue while in progress.
    static func cardBorder(_ task: TaskSummary) -> Color {
        task.status == .inProgress ? Theme.working.opacity(0.35) : Theme.border
    }

    static let progressSoft = Color(light: 0xEAF1FE, dark: 0x1C2638)

    /// The bar left of a panel row: blue in progress, gray ready, light gray blocked.
    static func bar(_ task: TaskSummary) -> Color {
        if task.isBlocked { return Theme.idle.opacity(0.55) }
        switch task.status {
        case .todo: return Theme.textSecondary
        default: return color(task.status)
        }
    }
}

/// The status ring: empty for To do, half for In progress, three quarters for In
/// review, a check for Done, a cross for Canceled.
struct TaskStatusRing: View {
    let status: TaskStatus
    var size: CGFloat = 13

    var body: some View {
        let color = TaskColors.color(status)
        ZStack {
            switch status {
            case .todo:
                Circle().strokeBorder(color, lineWidth: 1.4)
            case .inProgress, .inReview:
                Circle().strokeBorder(color, lineWidth: 1.4)
                PieSlice(fraction: status == .inProgress ? 0.5 : 0.75)
                    .fill(color)
                    .padding(size * 0.2)
            case .done:
                Circle().fill(color)
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(.white)
            case .canceled:
                Circle().strokeBorder(color, lineWidth: 1.4)
                Image(systemName: "xmark")
                    .font(.system(size: size * 0.45, weight: .bold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(status.label)
    }
}

private struct PieSlice: Shape {
    var fraction: Double

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        path.move(to: center)
        path.addArc(center: center, radius: min(rect.width, rect.height) / 2, startAngle: .degrees(-90), endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
        path.closeSubpath()
        return path
    }
}

/// A small rounded label under a task: agent, blocker, attachments, links.
struct TaskChip: View {
    enum Style { case agent, blocked, epic, plain }
    let icon: String?
    let text: String
    var style: Style = .plain

    var body: some View {
        HStack(spacing: 4) {
            if style == .agent {
                Circle().fill(Theme.working).frame(width: 6, height: 6)
            } else if let icon {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            }
            Text(text).lineLimit(1)
        }
        .font(.system(size: 11))
        .foregroundStyle(foreground)
        .padding(.horizontal, style == .plain ? 0 : 6)
        .padding(.vertical, style == .plain ? 0 : 2)
        .background {
            if style != .plain { RoundedRectangle(cornerRadius: 5).fill(background) }
        }
    }

    private var foreground: Color {
        switch style {
        case .agent: TaskColors.agentText
        case .blocked: TaskColors.blockedText
        case .epic: TaskColors.epicText
        case .plain: Theme.textSecondary
        }
    }

    private var background: Color {
        switch style {
        case .agent: TaskColors.agentSoft
        case .blocked: TaskColors.blockedSoft
        case .epic: TaskColors.epicSoft
        case .plain: .clear
        }
    }
}

/// The chips of a task, in the design's order: agent, blocked by, attachments, blocks.
struct TaskChips: View {
    let task: TaskSummary

    var body: some View {
        let working = TasksModel.shared.workingPane(for: task)
        if working != nil || task.epicID != nil || task.isBlocked || task.attachmentCount > 0 || task.blocksCount > 0 {
            HStack(spacing: 8) {
                EpicChip(task: task)
                if let working {
                    TaskChip(icon: nil, text: "\(working.agent) · \(working.tab)", style: .agent)
                        .help("\(working.agent) is working on this in \(working.tab)")
                }
                if task.isBlocked, let first = task.blockedBy.first {
                    TaskChip(icon: "lock", text: "Blocked by \(first.key)\(task.blockedBy.count > 1 ? " +\(task.blockedBy.count - 1)" : "")", style: .blocked)
                        .help("Waits on " + task.blockedBy.map { "\($0.key) \($0.title)" }.joined(separator: ", "))
                }
                if task.attachmentCount > 0 {
                    TaskChip(icon: "paperclip", text: "\(task.attachmentCount)")
                        .help("\(task.attachmentCount) attachment\(task.attachmentCount == 1 ? "" : "s")")
                }
                if task.blocksCount > 0 {
                    TaskChip(icon: "link", text: "blocks \(task.blocksCount)")
                        .help("\(task.blocksCount) open task\(task.blocksCount == 1 ? "" : "s") wait on this")
                }
            }
        }
    }
}

/// A status picker as a menu, labelled with the ring and the status.
struct TaskStatusMenu: View {
    let task: TaskSummary
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Menu {
            ForEach(TaskStatus.allCases) { status in
                Button {
                    TasksModel.shared.setStatus(task.id, to: status, from: task.status, undo: undoManager)
                } label: {
                    Label(status.label, systemImage: task.status == status ? "checkmark" : "")
                }
            }
        } label: {
            HStack(spacing: 6) {
                TaskStatusRing(status: task.status, size: 12)
                Text(task.status.label)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textPrimary)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .fixedSize()
        .help("Status")
    }
}

/// A project's initial in its color, like a workspace's.
struct ProjectBadge: View {
    let project: TaskProject
    var size: CGFloat = 20

    var body: some View {
        let workspace = project.workspaceID.flatMap(UUID.init(uuidString:)).flatMap { id in AppModel.shared.state.workspaces.first { $0.id == id } }
        let hex = workspace.map { AppModel.shared.color(for: $0) } ?? Theme.workspacePalette[abs(project.key.hashValue) % Theme.workspacePalette.count]
        RoundedRectangle(cornerRadius: size * 0.28)
            .fill(Color(hex: hex))
            .frame(width: size, height: size)
            .overlay(
                Text(String(project.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.55, weight: .semibold))
                    .foregroundStyle(.white)
            )
    }
}

/// A plain bordered button like the design's ("Open board", "Work on this").
struct TaskOutlineButtonStyle: ButtonStyle {
    var isProminent = false
    /// Small enough for a column or group header.
    var isCompact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: isCompact ? 11 : 12, weight: isProminent ? .semibold : (isCompact ? .medium : .regular)))
            .foregroundStyle(isProminent ? Color(nsColor: .windowBackgroundColor) : Theme.textPrimary)
            .padding(.horizontal, isCompact ? 7 : 10)
            .frame(height: isCompact ? 20 : 26)
            .background(isProminent ? Theme.textPrimary : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(isProminent ? .clear : Theme.border))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Rectangle())
    }
}

/// Drag payload for a task: "nems-task:<id>".
enum TaskDragPayload {
    static let prefix = "nems-task:"
    static func string(_ id: String) -> String { prefix + id }
    static func taskID(_ string: String) -> String? {
        string.hasPrefix(prefix) ? String(string.dropFirst(prefix.count)) : nil
    }
}

extension Date {
    /// "10:42" today, "Mon" this week, else "12 Dec".
    var taskTimeLabel: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(self) { return formatted(date: .omitted, time: .shortened) }
        if let days = calendar.dateComponents([.day], from: self, to: Date()).day, days < 6 {
            return formatted(.dateTime.weekday(.abbreviated))
        }
        return formatted(.dateTime.day().month(.abbreviated))
    }
}

extension View {
    /// Lets a task be dragged: onto a board column, or onto a pane to work on it there.
    /// While it is dragged, panes catch the drop instead of their terminals.
    func taskDraggable(_ task: TaskSummary) -> some View {
        onDrag {
            TasksModel.shared.beginDragging(task.id)
            return NSItemProvider(object: TaskDragPayload.string(task.id) as NSString)
        }
    }
}

extension TasksModel {
    /// Marks a task as being dragged until the mouse button is up.
    func beginDragging(_ id: String) {
        draggingTaskID = id
        Task { @MainActor in
            while NSEvent.pressedMouseButtons & 1 != 0 {
                try? await Task.sleep(for: .milliseconds(150))
            }
            try? await Task.sleep(for: .milliseconds(150))
            if draggingTaskID == id { draggingTaskID = nil }
        }
    }
}

/// Covers a terminal pane while a task is dragged: dropping it there starts work on it.
struct TaskDropCatcher: NSViewRepresentable {
    var onTargetChange: (Bool) -> Void
    var onDrop: (String) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.registerForDraggedTypes([.string])
        view.onTargetChange = onTargetChange
        view.onDrop = onDrop
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onTargetChange = onTargetChange
        view.onDrop = onDrop
    }

    final class CatcherView: NSView {
        var onTargetChange: ((Bool) -> Void)?
        var onDrop: ((String) -> Void)?

        private func taskID(_ info: NSDraggingInfo) -> String? {
            info.draggingPasteboard.string(forType: .string).flatMap(TaskDragPayload.taskID)
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            guard taskID(sender) != nil else { return [] }
            onTargetChange?(true)
            return .copy
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            taskID(sender) == nil ? [] : .copy
        }

        override func draggingExited(_ sender: NSDraggingInfo?) {
            onTargetChange?(false)
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            onTargetChange?(false)
            guard let id = taskID(sender) else { return false }
            onDrop?(id)
            return true
        }
    }
}

/// Board | List: a quiet switch the height of the outline buttons beside it.
struct BoardListSwitch: View {
    @Binding var isList: Bool

    var body: some View {
        IconSwitch(selection: $isList, segments: [
            .init(value: false, title: "Board", icon: "rectangle.split.3x1", help: "Show as a board"),
            .init(value: true, title: "List", icon: "list.bullet", help: "Show as a list"),
        ])
        .accessibilityLabel("View")
    }
}

/// A switch between a few choices, each with an icon and a title: the chosen one is a
/// raised tile, the others plain text.
struct IconSwitch<Value: Hashable>: View {
    struct Segment {
        let value: Value
        let title: String
        let icon: String
        var help: String?
    }

    @Binding var selection: Value
    let segments: [Segment]
    @Namespace private var tile

    var body: some View {
        HStack(spacing: 0) {
            ForEach(segments, id: \.value) { segment($0) }
        }
        .padding(2)
        .frame(height: 26)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border))
        .fixedSize()
        .accessibilityElement(children: .contain)
    }

    private func segment(_ segment: Segment) -> some View {
        let isOn = selection == segment.value
        return Button {
            withAnimation(.snappy(duration: 0.18)) { selection = segment.value }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: segment.icon).font(.system(size: 11))
                Text(segment.title)
            }
            .font(.system(size: 12, weight: isOn ? .medium : .regular))
            .foregroundStyle(isOn ? Theme.textPrimary : Theme.textSecondary)
            .padding(.horizontal, 9)
            .frame(maxHeight: .infinity)
            .background {
                if isOn {
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Theme.paneBackground)
                        .shadow(color: .black.opacity(0.08), radius: 1, y: 0.5)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Theme.border))
                        .matchedGeometryEffect(id: "tile", in: tile)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .help(segment.help ?? segment.title)
    }
}

/// "Work on it" on a hovered ready task: the agent it would go to, then the sheet.
struct WorkOnItButton: View {
    @Environment(AppModel.self) private var model
    let task: TaskSummary
    @State private var isHovered = false

    private var agent: String {
        let workspace = TasksModel.shared.project(task.projectID)?.workspaceID
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in model.state.workspaces.first { $0.id == id } } ?? model.selectedWorkspace
        return model.workAgent(for: workspace)
    }

    var body: some View {
        Button {
            TasksModel.shared.workOnTaskID = task.id
        } label: {
            HStack(spacing: 5) {
                AgentBadge(agent: agent, size: 13)
                Text("Work on it")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(isHovered ? Theme.chip : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Start an agent on \(task.key)")
        .transition(.opacity)
    }
}

/// The quick action a hovered task card offers: Work on it when it's ready, Mark done
/// when it's in review.
struct TaskHoverAction: View {
    let task: TaskSummary

    var body: some View {
        if task.isReady {
            WorkOnItButton(task: task)
        } else if task.status == .inReview {
            MarkDoneButton(task: task)
        }
    }
}

/// "Mark done" on a hovered task in review. ⌘Z puts it back.
struct MarkDoneButton: View {
    @Environment(\.undoManager) private var undoManager
    let task: TaskSummary
    @State private var isHovered = false

    var body: some View {
        Button {
            TasksModel.shared.setStatus(task.id, to: .done, from: task.status, undo: undoManager)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(TaskColors.color(.done))
                Text("Mark done")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.textPrimary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(isHovered ? Theme.chip : Theme.paneBackground, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border))
            .shadow(color: .black.opacity(0.06), radius: 2, y: 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Mark \(task.key) as done")
        .transition(.opacity)
    }
}
