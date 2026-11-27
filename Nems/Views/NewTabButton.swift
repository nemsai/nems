import AppKit
import SwiftUI

/// The "+" after the tabs. A click opens a tab. Hovering shows a second button beside it,
/// past a divider: a chevron with the native menu for a browser tab or pane. Room for it
/// is always kept, so the bar doesn't shift when it appears.
struct NewTabButton: View {
    @Environment(AppModel.self) private var model
    @State private var isHovered = false
    @State private var isPlusHovered = false
    @State private var isChevronHovered = false

    static let width: CGFloat = plusWidth + 9 + chevronWidth
    private static let plusWidth: CGFloat = 28
    private static let chevronWidth: CGFloat = 20
    private static let height: CGFloat = 26

    var body: some View {
        HStack(spacing: 0) {
            Button {
                model.newTab()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isPlusHovered ? Theme.textPrimary : Theme.textTertiary)
                    .frame(width: Self.plusWidth, height: Self.height)
                    .background(isPlusHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isPlusHovered = $0 }
            .help("New tab (⌘T)")
            .accessibilityLabel("New tab")

            Rectangle()
                .fill(Theme.border)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 4)
                .opacity(isHovered ? 1 : 0)

            Menu {
                menuItems
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(isChevronHovered ? Theme.textPrimary : Theme.textSecondary)
                    .frame(width: Self.chevronWidth, height: Self.height)
                    .background(isChevronHovered ? Theme.hoverRow : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { isChevronHovered = $0 }
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            .help("Browser tab or pane")
            .accessibilityLabel("More ways to add")
        }
        .frame(width: Self.width, height: Self.height, alignment: .leading)
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) { isHovered = hovering }
        }
        .contextMenu { menuItems }
    }

    @ViewBuilder private var menuItems: some View {
        Button("New Tab") { model.newTab() }
            .keyboardShortcut("t")
        Divider()
        Button("New Browser Tab") { model.openBrowserTab(url: nil) }
            .keyboardShortcut("b", modifiers: [.command, .shift])
        Button("Open Browser Pane Beside") { model.openBrowserPane(url: nil) }
            .keyboardShortcut("b", modifiers: [.command, .option])
            .disabled(model.selectedTab == nil)
        Divider()
        Button("New iOS & iPadOS Simulator Tab") { model.openSimulator(asTab: true) }
        Button("Open iOS & iPadOS Simulator Pane Beside") { model.openSimulator(asTab: false) }
            .disabled(model.selectedTab == nil)
    }
}
