import SwiftUI

extension View {
    /// A slim, faint scroll indicator instead of the system scroll bar, shown only when
    /// the content is taller than its scroll view. Apply to a `ScrollView`.
    func thinScrollIndicator() -> some View {
        modifier(ThinScrollIndicator())
    }
}

private struct ThinScrollIndicator: ViewModifier {
    @State private var geometry = ScrollMetrics()
    @State private var isHovering = false

    struct ScrollMetrics: Equatable {
        var offset: CGFloat = 0
        var content: CGFloat = 0
        var container: CGFloat = 0
    }

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: ScrollMetrics.self) { scroll in
                ScrollMetrics(offset: scroll.contentOffset.y, content: scroll.contentSize.height, container: scroll.containerSize.height)
            } action: { _, metrics in
                geometry = metrics
            }
            .overlay(alignment: .topTrailing) { indicator }
            .onHover { isHovering = $0 }
    }

    @ViewBuilder private var indicator: some View {
        let overflow = geometry.content - geometry.container
        if overflow > 1, geometry.container > 0 {
            let height = max(24, geometry.container * geometry.container / geometry.content)
            let progress = min(max(geometry.offset / overflow, 0), 1)
            Capsule()
                .fill(Theme.textSecondary.opacity(isHovering ? 0.4 : 0.18))
                .frame(width: 3, height: height)
                .offset(x: 1, y: (geometry.container - height) * progress)
                .animation(.easeOut(duration: 0.15), value: isHovering)
                .allowsHitTesting(false)
        }
    }
}
