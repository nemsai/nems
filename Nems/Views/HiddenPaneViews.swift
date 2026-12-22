import SwiftUI

/// Hidden panes where they were: side by side, each folds to a 34-point rail; in a stack,
/// to a header row that keeps showing the last line. Several hidden next to each other
/// line up in the same way.
struct HiddenPaneStrip: View {
    let panes: [Pane]
    /// The axis of the split they fold in.
    let axis: SplitAxis

    static let thickness: CGFloat = 34

    /// The room they take along that axis.
    static func length(count: Int) -> CGFloat {
        CGFloat(count) * thickness + CGFloat(max(0, count - 1)) * AppModel.splitGap
    }

    var body: some View {
        if axis == .horizontal {
            HStack(spacing: AppModel.splitGap) {
                ForEach(panes) { HiddenPaneFold(pane: $0, style: .rail) }
            }
        } else {
            VStack(spacing: AppModel.splitGap) {
                ForEach(panes) { HiddenPaneFold(pane: $0, style: .header) }
            }
        }
    }
}

/// One hidden pane, as a rail or a header row. Click to show it; hover a second to peek
/// at its last lines.
struct HiddenPaneFold: View {
    enum Style { case rail, header }

    @Environment(AppModel.self) private var model
    let pane: Pane
    let style: Style
    @State private var isHovered = false
    @State private var isPeeking = false
    @State private var peekTask: Task<Void, Never>?

    var body: some View {
        let state = model.hiddenPaneState(pane.id)
        let colors = HiddenPaneColors(state)
        Group {
            switch style {
            case .rail: rail(state)
            case .header: header(state)
            }
        }
        // Hovered: a little darker, with a stronger edge, to say it can be clicked.
        .background(isHovered ? Theme.hoverRow.opacity(0.3) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .background(colors.fill, in: RoundedRectangle(cornerRadius: 10))
        .background(Theme.paneBackground.opacity(Theme.surfaceOpacity), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isHovered ? colors.hoverBorder : colors.border, lineWidth: 1)
        }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .pointerStyle(.link)
        .onTapGesture { model.showPane(pane.id) }
        .onHover(perform: hoverChanged)
        .popover(isPresented: $isPeeking, arrowEdge: style == .rail ? .leading : .bottom) {
            HiddenPanePeek(pane: pane)
        }
        .contextMenu {
            Button("Show Pane") { model.showPane(pane.id) }
            if pane.isTerminal {
                Button("Mark as Seen") { model.markHiddenPaneSeen(pane.id) }
                    .disabled(state == .quiet)
                if let title = model.restartCommandTitle(pane.id) {
                    Button(title) { model.restartCommand(pane.id) }
                }
            }
            Divider()
            Button("Close Pane") { model.closePane(pane.id) }
        }
        .help("\(title) is hidden. Click to show it (⌘⇧H).")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(pane.isTerminal ? "Hidden pane \(title), \(HiddenPaneColors.description(state))" : "Hidden \(pane.isBrowser ? "browser" : pane.isTasksBoard ? "tasks" : "simulator") pane \(title)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { model.showPane(pane.id) }
    }

    private var title: String { model.paneTitle(pane.id) }

    /// A browser or simulator pane has no output to count: its kind stands in for the dot.
    @ViewBuilder private func marker(_ state: HiddenPaneState) -> some View {
        if pane.isTasksBoard {
            Image(systemName: "checklist").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        } else if pane.isBrowser {
            Image(systemName: "globe").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        } else if pane.isSimulator {
            Image(systemName: "iphone").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
        } else {
            HiddenPaneDot(state: state)
        }
    }

    /// What the row shows after the title: the page's address, the simulator, or the
    /// terminal's latest line.
    private var detail: String? {
        if pane.isBrowser {
            let url = BrowserRegistry.shared.existing(pane.id)?.url?.absoluteString ?? pane.browser?.url
            return url.map { $0.replacingOccurrences(of: #"^https?://"#, with: "", options: .regularExpression) }
        }
        if pane.isSimulator { return pane.simulator?.name }
        if pane.isTasksBoard { return "Tasks" }
        return HiddenPaneMonitor.shared.activity[pane.id]?.lastLine
    }

    /// The command it runs, when the title is something else.
    private var command: String? {
        guard let command = pane.running.flatMap({ AppModel.commandTitle($0.command) }), command != title else { return nil }
        return command
    }

    private func rail(_ state: HiddenPaneState) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "chevron.left")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            marker(state)
            if case .output(let count) = state {
                Text(Self.shortCount(count))
                    .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                    .foregroundStyle(Theme.working)
            }
            VerticalText {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.textPrimary)
                    if let command {
                        Text(command)
                            .font(Theme.mono)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .frame(width: HiddenPaneStrip.thickness)
        .frame(maxHeight: .infinity)
        .clipped()
    }

    private func header(_ state: HiddenPaneState) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textSecondary)
            marker(state)
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
                .layoutPriority(2)
            if let command {
                Text(command)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            // The latest line, like a ticker.
            if let line = detail, line != title {
                Text(line)
                    .font(Theme.mono)
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            if pane.isTerminal {
                HiddenPaneBadge(state: state, quietSince: quietSince)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: HiddenPaneStrip.thickness)
        .frame(maxWidth: .infinity)
    }

    /// Since the last output, or since it was hidden.
    private var quietSince: Date? {
        let activity = HiddenPaneMonitor.shared.activity[pane.id]
        return activity?.lastOutputAt ?? activity?.since
    }

    private func hoverChanged(_ hovering: Bool) {
        isHovered = hovering
        peekTask?.cancel()
        // Only terminals have lines to peek at.
        if hovering, pane.isTerminal {
            peekTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, isHovered else { return }
                isPeeking = true
            }
        } else {
            isPeeking = false
        }
    }

    static func shortCount(_ count: Int) -> String {
        count > 999 ? "999+" : "\(count)"
    }
}

/// One dot, five states; a soft ring means "changed since you hid it".
struct HiddenPaneDot: View {
    let state: HiddenPaneState

    var body: some View {
        let colors = HiddenPaneColors(state)
        Circle()
            .fill(colors.dot)
            .frame(width: 7, height: 7)
            .padding(2.5)
            .background {
                if state != .quiet {
                    Circle().fill(colors.dot.opacity(0.22))
                }
            }
    }
}

/// The word or count at the end of a header row.
struct HiddenPaneBadge: View {
    let state: HiddenPaneState
    var quietSince: Date?

    var body: some View {
        switch state {
        case .quiet:
            TimelineView(.periodic(from: .now, by: 30)) { context in
                Text(quietText(now: context.date))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
            }
        case .output(let count):
            capsule(HiddenPaneFold.shortCount(count) + " new")
        case .error:
            capsule("error")
        case .needsYou:
            capsule("needs you")
        case .done:
            capsule("done")
        }
    }

    private func capsule(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(HiddenPaneColors(state).dot, in: Capsule())
            .fixedSize()
    }

    private func quietText(now: Date) -> String {
        guard let quietSince else { return "quiet" }
        let minutes = Int(now.timeIntervalSince(quietSince) / 60)
        if minutes < 1 { return "quiet" }
        if minutes < 60 { return "quiet · \(minutes) min" }
        return "quiet · \(minutes / 60) h"
    }
}

/// The same colours in every style.
struct HiddenPaneColors {
    let dot: Color
    let fill: Color
    let border: Color
    let hoverBorder: Color

    init(_ state: HiddenPaneState) {
        switch state {
        case .quiet:
            dot = Theme.idle
            fill = .clear
            border = Theme.border
            hoverBorder = Theme.textSecondary.opacity(0.3)
            return
        case .output: dot = Theme.working
        case .error: dot = Theme.failure
        case .needsYou: dot = Theme.alert
        case .done: dot = Theme.done
        }
        fill = dot.opacity(0.07)
        border = dot.opacity(0.35)
        hoverBorder = dot.opacity(0.45)
    }

    static func description(_ state: HiddenPaneState) -> String {
        switch state {
        case .quiet: "no output since it was hidden"
        case .output(let count): count == 1 ? "1 new line" : "\(count) new lines"
        case .error: "output looks like an error"
        case .needsYou: "an agent needs you"
        case .done: "finished"
        }
    }
}

/// The last lines of a hidden pane, without opening it.
private struct HiddenPanePeek: View {
    @Environment(AppModel.self) private var model
    let pane: Pane

    var body: some View {
        let lines = HiddenPaneMonitor.shared.activity[pane.id]?.tail ?? []
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                HiddenPaneDot(state: model.hiddenPaneState(pane.id))
                Text(model.paneTitle(pane.id))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("Click to show")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
            }
            if lines.isEmpty {
                Text("No output since you hid it.")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(Theme.mono)
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 440, alignment: .leading)
    }
}

/// Text turned to read top to bottom, as on a rail; its width becomes its height.
private struct VerticalText<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var size: CGSize = .zero

    var body: some View {
        content
            .fixedSize()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .rotationEffect(.degrees(90))
            .frame(width: size.height, height: size.width)
    }
}
