import NemsProtocol
import SwiftUI

/// The sidebar's Scheduled row, next to Keep awake: running, or when the next run is,
/// and a red dot when a run failed or needs you. Shows the Scheduled page in the main
/// window, and stays selected while it's shown.
struct ScheduledSidebarRow: View {
    @State private var scheduled = ScheduledTasks.shared
    @State private var isHovered = false

    var body: some View {
        Button {
            scheduled.show()
        } label: {
            SidebarCardRow(
                icon: "clock",
                iconColor: scheduled.activeRuns.isEmpty ? Theme.textTertiary : Theme.working,
                title: "Scheduled",
                isBold: scheduled.isShown
            ) {
                HStack(spacing: 6) {
                    Text(shortStatus.text).foregroundStyle(shortStatus.color)
                    if !scheduled.unseenProblems.isEmpty {
                        Circle()
                            .fill(Theme.alert)
                            .frame(width: 7, height: 7)
                            .help(scheduled.unseenProblems.count == 1 ? "A run failed or needs you" : "\(scheduled.unseenProblems.count) runs failed or need you")
                    }
                }
            }
            .background(scheduled.isShown ? Theme.selectedRow : isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Scheduled tasks: \(scheduled.sidebarSummary)")
        .accessibilityLabel("Scheduled tasks, \(scheduled.sidebarSummary)")
        .accessibilityAddTraits(scheduled.isShown ? [.isSelected, .isButton] : .isButton)
    }

    /// One or two words for the card; the full summary is in the tooltip.
    private var shortStatus: (text: String, color: Color) {
        if scheduled.activeRuns.contains(where: { $0.outcome == .needsYou }) { return ("Needs you", Theme.alertText) }
        if !scheduled.activeRuns.isEmpty { return ("Running", Theme.working) }
        if let next = scheduled.nextRun { return (ScheduledTasks.shortWhen(next.at), Theme.textSecondary) }
        return ("None", Theme.textSecondary)
    }
}

/// A scheduled run in the Agents list, with a clock: it behaves like an agent. Clicking
/// opens it on the Scheduled page, to watch or stop it.
struct ScheduledRunAgentRow: View {
    let run: ScheduledRun
    @State private var isHovered = false

    private var task: ScheduledTask? { ScheduledTasks.shared.task(run.taskID) }
    private var needsYou: Bool { run.outcome == .needsYou }

    var body: some View {
        Button {
            ScheduledTasks.shared.show(task: run.taskID, run: run.id)
        } label: {
            HStack(spacing: 9) {
                if let agent = task?.action.agent {
                    AgentBadge(agent: agent, state: needsYou ? .blocked : .working, size: 22)
                } else {
                    Image(systemName: "apple.terminal")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.working)
                        .frame(width: 22, height: 22)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(run.taskName)
                        .font(.system(size: 12.5, weight: needsYou ? .semibold : .medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 3) {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                        Text("Scheduled · \(task?.workspaceName ?? "")")
                            .lineLimit(1)
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(Theme.textSecondary)
                }
                Spacer(minLength: 4)
                Group {
                    if needsYou {
                        Text("Needs you").foregroundStyle(Theme.alertText)
                    } else {
                        ElapsedText(since: run.startedAt).foregroundStyle(Theme.working)
                    }
                }
                .font(.system(size: 11, weight: needsYou ? .semibold : .regular))
                .fixedSize()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, Theme.isCompact ? 3 : 5)
            .background(needsYou ? Theme.alertSoft : isHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9).strokeBorder(needsYou ? Theme.alertBorder : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(needsYou ? "Waiting for you: \(run.question ?? "")" : "Scheduled run — click to watch or stop it")
        .accessibilityLabel("\(run.taskName), scheduled run, \(needsYou ? "needs you" : "running")")
    }
}
