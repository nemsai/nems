import SwiftUI

/// A shortcut shown while ⌘ is held (`ShortcutHints`), such as "⌘1" on a tab.
struct ShortcutBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, 5)
            .frame(height: 18)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: 5))
            .transition(.opacity.combined(with: .scale(scale: 0.85)))
            .accessibilityHidden(true)
    }
}
