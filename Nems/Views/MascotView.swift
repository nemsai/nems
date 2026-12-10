import SwiftUI
import AppKit

/// The mascot's state, from the agents it watches over.
enum MascotMood: Equatable {
    /// An agent needs you: the meerkat stands up and looks at you.
    case lookout
    /// Agents are running.
    case working
    /// Every agent finished.
    case done
    /// No agent is running.
    case asleep

    init(_ summary: AgentSummary) {
        if summary.needsYou > 0 {
            self = .lookout
        } else if summary.working > 0 {
            self = .working
        } else if summary.done + summary.failed > 0 {
            self = .done
        } else {
            self = .asleep
        }
    }

    var description: String {
        switch self {
        case .lookout: "An agent needs you"
        case .working: "Agents are working"
        case .done: "All agents finished"
        case .asleep: "No agents running"
        }
    }
}

/// The meerkat lookout, drawn from the design's 40×40 artwork. Each mood is a still
/// frame, as used for the 18-point menu bar icon.
struct MascotView: View {
    var size: CGFloat = 18
    /// Nil draws the plain mascot, without a state.
    var mood: MascotMood? = nil

    var body: some View {
        Canvas { context, canvasSize in
            let scale = canvasSize.width / 40
            func ellipse(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat, _ color: UInt32) {
                let rect = CGRect(x: (cx - rx) * scale, y: (cy - ry) * scale, width: rx * 2 * scale, height: ry * 2 * scale)
                context.fill(Path(ellipseIn: rect), with: .color(Color(nsColor: NSColor(rgb: color))))
            }
            ellipse(20, 22, 14, 13, 0xD8B07A) // head
            ellipse(8, 15, 4, 4, 0xB98A52) // ears
            ellipse(32, 15, 4, 4, 0xB98A52)
            ellipse(20, 27, 9, 7, 0xF1DDB8) // muzzle
            ellipse(14.5, 20, 4, 5, 0x4A3524) // eye mask
            ellipse(25.5, 20, 4, 5, 0x4A3524)

            switch mood {
            case .asleep:
                // Closed eyes.
                var lids = Path()
                lids.move(to: CGPoint(x: 12.5 * scale, y: 20.5 * scale))
                lids.addQuadCurve(to: CGPoint(x: 16.5 * scale, y: 20.5 * scale), control: CGPoint(x: 14.5 * scale, y: 22 * scale))
                lids.move(to: CGPoint(x: 23.5 * scale, y: 20.5 * scale))
                lids.addQuadCurve(to: CGPoint(x: 27.5 * scale, y: 20.5 * scale), control: CGPoint(x: 25.5 * scale, y: 22 * scale))
                context.stroke(lids, with: .color(Color(nsColor: NSColor(rgb: 0xF1DDB8))), lineWidth: 1.4 * scale)
            case .working:
                // Reading: eyes look down at the work.
                ellipse(15, 21.5, 2, 2, 0x1D1C1A)
                ellipse(25, 21.5, 2, 2, 0x1D1C1A)
            case .lookout, .done, nil:
                ellipse(15, 20, 2, 2, 0x1D1C1A)
                ellipse(25, 20, 2, 2, 0x1D1C1A)
            }
            ellipse(20, 27, 2.6, 1.8, 0x3A2A1E) // nose

            // A small badge in the corner says what is going on.
            let badge = CGRect(x: 27 * scale, y: 1 * scale, width: 12 * scale, height: 12 * scale)
            switch mood {
            case .lookout:
                context.fill(Path(ellipseIn: badge), with: .color(Color(nsColor: NSColor(rgb: 0xC2410C))))
                var mark = Path()
                mark.move(to: CGPoint(x: 33 * scale, y: 3.8 * scale))
                mark.addLine(to: CGPoint(x: 33 * scale, y: 7.6 * scale))
                context.stroke(mark, with: .color(.white), style: StrokeStyle(lineWidth: 1.8 * scale, lineCap: .round))
                context.fill(Path(ellipseIn: CGRect(x: 32.05 * scale, y: 9 * scale, width: 1.9 * scale, height: 1.9 * scale)), with: .color(.white))
            case .done:
                context.fill(Path(ellipseIn: badge), with: .color(Color(nsColor: NSColor(rgb: 0x15803D))))
                var check = Path()
                check.move(to: CGPoint(x: 30 * scale, y: 7 * scale))
                check.addLine(to: CGPoint(x: 32.3 * scale, y: 9.3 * scale))
                check.addLine(to: CGPoint(x: 36 * scale, y: 4.8 * scale))
                context.stroke(check, with: .color(.white), style: StrokeStyle(lineWidth: 1.6 * scale, lineCap: .round, lineJoin: .round))
            case .asleep:
                let z = Text("z").font(.system(size: 9 * scale, weight: .bold, design: .rounded)).foregroundStyle(Color(nsColor: NSColor(rgb: 0x8F8A80)))
                context.draw(z, at: CGPoint(x: 34 * scale, y: 6 * scale))
            case .working, nil:
                break
            }
        }
        .frame(width: size, height: size)
        .accessibilityLabel(mood.map { "Nems: \($0.description)" } ?? "Nems")
    }

    /// The mascot as an image, for places that only take images (the menu bar).
    @MainActor
    static func image(mood: MascotMood, size: CGFloat) -> NSImage {
        let renderer = ImageRenderer(content: MascotView(size: size, mood: mood))
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        let image = renderer.nsImage ?? NSImage(size: NSSize(width: size, height: size))
        image.isTemplate = false
        image.accessibilityDescription = "Nems: \(mood.description)"
        return image
    }
}


/// The menu bar icon: the logo's meerkat (MascotView) in one colour. A template image, so
/// macOS tints it for light and dark menu bars. The eye masks are cut out and the eyes
/// inside them show what the agents are doing.
enum MenuBarIcon {
    /// Wide enough for the face and the "needs you" badge, a little smaller than the system's own
    /// menu bar icons (22×18) so it sits lighter in the bar.
    static let size = NSSize(width: 20, height: 16)

    /// Keeping the Mac awake: a coffee cup on the face's top right.
    private static let cup: NSImage? = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 7.5, weight: .semibold))
    /// The cup's left edge: over the ear, clear of the eye.
    private static let cupX: CGFloat = 14.5
    /// Room above the face for the cup, and as much below, so the face doesn't move up or down.
    private static let cupRise: CGFloat = 2
    /// The clear line around the cup that sets it apart from the face.
    private static let cupOutline: CGFloat = 1

    @MainActor
    static func image(mood: MascotMood, keepingAwake: Bool = false) -> NSImage {
        let cup = keepingAwake ? cup : nil
        let rise = cup == nil ? 0 : cupRise
        let cupRect = cup.map { CGRect(origin: CGPoint(x: cupX, y: 0), size: $0.size) } ?? .zero
        let canvas = NSSize(width: max(size.width, cupRect.maxX), height: size.height + 2 * rise)
        let image = NSImage(size: canvas, flipped: true) { _ in
            guard let cg = NSGraphicsContext.current?.cgContext else { return false }
            cg.saveGState()
            // Asleep fades back (55%), the rest is solid.
            cg.setAlpha(mood == .asleep ? 0.55 : 1)
            // Cut-outs clear only the meerkat, inside this layer.
            cg.beginTransparencyLayer(auxiliaryInfo: nil)
            draw(mood, in: CGRect(origin: CGPoint(x: 0, y: rise), size: size), badgeOnLeft: cup != nil, cg: cg)
            if let cup {
                // The cup's shape, a little larger, cut out of the face.
                for angle in stride(from: 0, to: 2 * CGFloat.pi, by: .pi / 8) {
                    cup.draw(in: cupRect.offsetBy(dx: cos(angle) * cupOutline, dy: sin(angle) * cupOutline),
                             from: .zero, operation: .destinationOut, fraction: 1, respectFlipped: true, hints: nil)
                }
            }
            cg.endTransparencyLayer()
            cg.restoreGState()
            if let cup {
                // Solid even when the face is asleep: the Mac is being kept awake.
                cup.draw(in: cupRect)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Nems: \(mood.description)"
        return image
    }

    /// The face on MascotView's 40-unit grid (y down): ears, head, eye masks and muzzle
    /// as there; what is light in the logo is cut out here.
    private static func draw(_ mood: MascotMood, in rect: CGRect, badgeOnLeft: Bool, cg: CGContext) {
        // The grid's x 4…37.6 (ears to badge) and y 9…35 (badge to chin) fill the image.
        let s = min(rect.width / 33.6, rect.height / 26)
        let originX = rect.minX + (rect.width - 33.6 * s) / 2 - 4 * s
        let originY = rect.minY + (rect.height - 26 * s) / 2 - 9 * s
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: originX + x * s, y: originY + y * s) }
        func box(_ cx: CGFloat, _ cy: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> CGRect {
            CGRect(x: originX + (cx - rx) * s, y: originY + (cy - ry) * s, width: 2 * rx * s, height: 2 * ry * s)
        }
        func arc(_ cx: CGFloat, _ cy: CGFloat, bend: CGFloat) {
            cg.setLineWidth(1.3 * s)
            cg.move(to: p(cx - 2.1, cy))
            cg.addQuadCurve(to: p(cx + 2.1, cy), control: p(cx, cy + bend))
            cg.strokePath()
        }
        cg.setFillColor(NSColor.black.cgColor)
        cg.setStrokeColor(NSColor.black.cgColor)
        cg.setLineCap(.round)

        // Ears and head.
        cg.fillEllipse(in: box(8, 15, 4, 4))
        cg.fillEllipse(in: box(32, 15, 4, 4))
        cg.fillEllipse(in: box(20, 22, 14, 13))

        // Cut out: the eye masks (a little wider when it looks at you) and the muzzle.
        cg.setBlendMode(.clear)
        let wide: CGFloat = mood == .lookout ? 0.4 : 0
        cg.fillEllipse(in: box(14.5, 20, 4 + wide, 5 + wide))
        cg.fillEllipse(in: box(25.5, 20, 4 + wide, 5 + wide))
        cg.fillEllipse(in: box(20, 29.4, 5.6, 3.9))
        cg.setBlendMode(.normal)

        // The eyes, back inside the masks.
        switch mood {
        case .lookout:
            cg.fillEllipse(in: box(15, 20, 2.2, 2.2))
            cg.fillEllipse(in: box(25, 20, 2.2, 2.2))
        case .working:
            // Looking down at the work.
            cg.fillEllipse(in: box(15.2, 21.8, 1.9, 1.9))
            cg.fillEllipse(in: box(24.8, 21.8, 1.9, 1.9))
        case .done:
            // Happy, curving up.
            arc(14.7, 21.2, bend: -2.8)
            arc(25.3, 21.2, bend: -2.8)
        case .asleep:
            // Closed, curving down.
            arc(14.7, 19.8, bend: 2.4)
            arc(25.3, 19.8, bend: 2.4)
        }
        // The nose, at the top of the muzzle.
        cg.fillEllipse(in: box(20, 27.6, 2.3, 1.6))

        if mood == .lookout {
            // A badge cut into the corner: an agent needs you. On the left when the cup
            // has the right one, far enough in that it isn't clipped.
            let x: CGFloat = badgeOnLeft ? 7.4 : 34.2
            cg.setBlendMode(.clear)
            cg.fillEllipse(in: box(x, 12.8, 4.4, 4.4))
            cg.setBlendMode(.normal)
            cg.fillEllipse(in: box(x, 12.8, 3.1, 3.1))
        }
    }
}

#Preview {
    HStack(spacing: 20) {
        MascotView(size: 80, mood: .lookout)
        MascotView(size: 80, mood: .working)
        MascotView(size: 80, mood: .done)
        MascotView(size: 80, mood: .asleep)
    }
    .padding()
}
