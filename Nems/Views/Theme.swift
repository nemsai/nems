import SwiftUI
import AppKit

/// Brand colors from the design, each with a light and a dark variant.
enum Theme {
    static let windowBackground = Color(light: 0xFBFAF8, dark: 0x1C1B19)
    static let chromeBackground = Color(light: 0xF7F5F1, dark: 0x232220)
    static let sidebarTint = Color(light: 0xF2F0EB, dark: 0x262521)
    static let border = Color(light: 0xE2DED6, dark: 0x3A3833)
    static let hairline = Color(light: 0xEEEBE5, dark: 0x302E2A)
    static let paneBackground = Color(light: 0xFFFFFF, dark: 0x1A1917)
    /// Clearly darker than hover, so the selected row stands out.
    static let selectedRow = Color(light: 0xDDD8CC, dark: 0x3E3B35)
    static let hoverRow = Color(light: 0xEBE8E1, dark: 0x2E2C28)
    static let chip = Color(light: 0xF2F0EB, dark: 0x2C2A26)

    static let textPrimary = Color(light: 0x1D1C1A, dark: 0xECEAE6)
    static let textSecondary = Color(light: 0x6B6760, dark: 0xA29E96)
    static let textTertiary = Color(light: 0x3D3A35, dark: 0xC9C5BD)

    /// Warm amber used for toggles and the selected state of panel buttons.
    static let accent = Color(light: 0xB5782C, dark: 0xD8A35C)
    static let accentSoft = Color(light: 0xF6ECDC, dark: 0x3A2F20)
    static let accentBorder = Color(light: 0xD9C4A2, dark: 0x6A5232)
    static let accentText = Color(light: 0x6B4515, dark: 0xE8C48E)

    /// Strong color reserved for "needs you".
    static let alert = Color(light: 0xC2410C, dark: 0xF97316)
    static let alertText = Color(light: 0x9A3412, dark: 0xFDBA74)
    static let alertSoft = Color(light: 0xFDF1E8, dark: 0x3A2418)
    static let alertBorder = Color(light: 0xF3C9AE, dark: 0x6B3A20)

    static let working = Color(light: 0x2563EB, dark: 0x60A5FA)
    static let done = Color(light: 0x15803D, dark: 0x4ADE80)
    /// Output that looks like an error, in a hidden pane's dot.
    static let failure = Color(light: 0xB91C1C, dark: 0xF87171)
    static let idle = Color(light: 0xA8A39A, dark: 0x6B6760)

    static let mono = Font.system(size: 11, design: .monospaced)

    /// How opaque the window's surfaces are (Settings → Appearance → Window).
    static var surfaceOpacity: Double { AppearanceStore.shared.surfaceOpacity }

    /// Rows in the sidebar, tighter in the compact density.
    static var isCompact: Bool { AppearanceStore.shared.sidebarDensity == .compact }

    /// Colors offered for workspaces and groups.
    static let workspacePalette: [String] = [
        "#2F6E5E", "#3B5BA9", "#9A5B1E", "#7A3E9D", "#B23A48", "#4D7C0F", "#0E7490", "#57534E",
    ]

    static func colorName(_ hex: String) -> String {
        guard let index = workspacePalette.firstIndex(of: hex) else { return hex }
        return ["Green", "Blue", "Amber", "Purple", "Red", "Olive", "Teal", "Stone"][index]
    }

    /// A colored dot for menus. Menus draw symbol images as one-color templates, which
    /// loses the color, so this is a plain bitmap that keeps it.
    static func swatch(_ hex: String, checked: Bool = false) -> Image {
        let size = NSSize(width: 14, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor(Color(hex: hex)).setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
            if checked {
                NSColor.white.setStroke()
                let check = NSBezierPath()
                check.lineWidth = 1.6
                check.lineCapStyle = .round
                check.move(to: NSPoint(x: 4.2, y: 7.2))
                check.line(to: NSPoint(x: 6.2, y: 5))
                check.line(to: NSPoint(x: 9.8, y: 9.2))
                check.stroke()
            }
            return true
        }
        image.isTemplate = false
        return Image(nsImage: image)
    }
}

extension Color {
    /// Pure, so code off the main thread can use it (diffs are colored in the background).
    nonisolated init(light: UInt32, dark: UInt32) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(rgb: isDark ? dark : light)
        })
    }

    /// Parses `#RRGGBB`; falls back to the first palette color.
    init(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        self.init(nsColor: NSColor(rgb: UInt32(digits, radix: 16) ?? 0x2F6E5E))
    }
}

extension NSColor {
    nonisolated convenience init(rgb: UInt32) {
        self.init(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }
}

/// Native translucent sidebar material.
struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
