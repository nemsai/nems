import SwiftUI

/// What was just closed, for the Undo notice.
struct ClosedTabsNotice: Identifiable, Equatable {
    let id = UUID()
    /// The closed tabs, in the order they were closed.
    let tabIDs: [UUID]
    let title: String
}

/// "Closed “zsh”  Undo  ⌘⇧T", at the bottom of the window for a few seconds after a close.
struct ClosedTabsNoticeView: View {
    @Environment(AppModel.self) private var model
    let notice: ClosedTabsNotice

    var body: some View {
        HStack(spacing: 10) {
            Text(notice.title)
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(Theme.textPrimary)
            Button("Undo") { model.undoClose(notice.tabIDs) }
                .buttonStyle(.plain)
                .fontWeight(.semibold)
                .foregroundStyle(Theme.accentText)
                .help("Brings the tab back with what ran in it (⌘⇧T)")
            Button {
                model.closedTabsNotice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Theme.chromeBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.border))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .frame(maxWidth: 420)
    }
}
