import SwiftUI

/// A small, still dot for plain shell commands, apart from the agents' spinner: amber
/// while a long command runs, green when one finished out of sight, a red ring when it
/// failed.
struct CommandActivityDot: View {
    let activity: CommandActivity
    var size: CGFloat = 6

    var body: some View {
        Group {
            if activity.isFailure {
                Circle()
                    .strokeBorder(Theme.alert, lineWidth: 1.5)
                    .frame(width: size + 2, height: size + 2)
            } else {
                Circle()
                    .fill(color)
                    .frame(width: size, height: size)
            }
        }
        .help(Self.description(of: activity))
        .accessibilityLabel(Self.description(of: activity))
    }

    private var color: Color {
        switch activity {
        case .running: Theme.accent
        case .finished: Theme.done
        }
    }

    static func description(of activity: CommandActivity) -> String {
        switch activity {
        case .running(let command, let startedAt):
            return "\(short(command)) — running for \(duration(Date().timeIntervalSince(startedAt)))"
        case .finished(let finished):
            let status = finished.exitStatus.map { $0 == 0 ? "" : ", exit status \($0)" } ?? ""
            return "\(short(finished.command)) — finished after \(duration(finished.duration))\(status)"
        }
    }

    private static func short(_ command: String) -> String {
        let line = command.split(separator: "\n").first.map(String.init) ?? command
        return line.count > 60 ? String(line.prefix(59)) + "…" : line
    }

    private static func duration(_ interval: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = interval < 60 ? [.second] : interval < 3600 ? [.minute, .second] : [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: interval) ?? "\(Int(interval))s"
    }
}
