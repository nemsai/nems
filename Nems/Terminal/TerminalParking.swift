import AppKit
import GhosttyTerminal

/// Keeps terminals that are not on screen alive in an invisible window.
///
/// A Ghostty surface only exists while its view is in a window. Parking the views of
/// hidden panes here means every pane, shown or not, keeps a live screen that agent
/// detection can read, and showing a tab never starts from a blank terminal.
final class TerminalParking {
    static let shared = TerminalParking()

    private let window: NSWindow

    /// Roughly the size of a pane, so parked terminals start with a realistic grid.
    private static let size = NSSize(width: 1000, height: 640)

    private init() {
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.collectionBehavior = [.ignoresCycle, .transient, .stationary]
        window.contentView = NSView(frame: NSRect(origin: .zero, size: Self.size))
    }

    /// The size of the last terminal shown in a pane: what a terminal that has never been
    /// on screen most likely gets, so it starts at that size instead of being resized.
    var typicalSize: NSSize?

    /// The size a pane's terminal will have on screen, worked out from its tab's layout
    /// (set by the app model). A new terminal is parked at it, so its program starts at
    /// the grid it will be shown at: an agent resumed in a tab not open yet doesn't redraw
    /// its whole conversation a second time when the tab is opened.
    var expectedSize: ((UUID) -> NSSize?)?

    /// Moves a terminal view here, unless a pane on screen is showing it.
    ///
    /// The terminal keeps the size it had on screen. Resizing it would make the program
    /// in it redraw, twice per tab switch; agents like Claude Code re-render their whole
    /// conversation on every resize, which shows as seconds of flicker.
    func park(_ view: NemsTerminalView, expected: NSSize? = nil) {
        guard view.superview == nil || view.window == window else { return }
        let size = view.frame.width > 1 && view.frame.height > 1 ? view.frame.size : (expected ?? typicalSize ?? Self.size)
        view.frame = NSRect(origin: .zero, size: size)
        if window.frame.width < size.width || window.frame.height < size.height {
            // Big enough to hold any pane without clipping the parked surface.
            window.setContentSize(NSSize(width: max(window.frame.width, size.width), height: max(window.frame.height, size.height)))
            window.contentView?.frame.size = window.frame.size
        }
        view.autoresizingMask = []
        window.contentView?.addSubview(view)
        // Parked terminals keep parsing output but stop drawing frames.
        view.setSurfaceVisible(false)
    }

    func isParked(_ view: NSView) -> Bool {
        view.window == window
    }
}
