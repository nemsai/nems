#!/usr/bin/env swift
// Draws the background of the release DMG's window: Packaging/dmg/background.png and
// background@2x.png. Run it again after changing anything here:
//
//   swift scripts/make-dmg-background.swift
//
// The window is 660 × 400 points. scripts/release.sh puts the app's icon at (180, 190)
// and the Applications shortcut at (480, 190), both centers, measured from the top left;
// the arrow runs between them. Finder draws the icons' names below them in the system's
// text color: black in light mode, white in dark mode, where they're faint on this light
// background. The hint line says what to do either way.
import AppKit

let size = CGSize(width: 660, height: 400)
let appX: CGFloat = 180, applicationsX: CGFloat = 480, iconsY: CGFloat = 190

// Theme.windowBackground, Theme.accent, Theme.textSecondary (light).
let background = NSColor(srgbRed: 0xFB / 255, green: 0xFA / 255, blue: 0xF8 / 255, alpha: 1)
let accent = NSColor(srgbRed: 0xB5 / 255, green: 0x78 / 255, blue: 0x2C / 255, alpha: 1)
let secondary = NSColor(srgbRed: 0x6B / 255, green: 0x67 / 255, blue: 0x60 / 255, alpha: 1)

func render(scale: CGFloat, to url: URL) throws {
    let pixels = NSSize(width: size.width * scale, height: size.height * scale)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(pixels.width), pixelsHigh: Int(pixels.height),
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { throw CocoaError(.fileWriteUnknown) }
    rep.size = NSSize(width: size.width, height: size.height)  // points, so it's @2x at 2

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // From the top, like Finder's icon positions.
    let flip = NSAffineTransform()
    flip.translateX(by: 0, yBy: size.height)
    flip.scaleX(by: 1, yBy: -1)
    flip.concat()

    background.setFill()
    NSRect(origin: .zero, size: size).fill()

    // A soft band behind the two icons.
    NSColor(srgbRed: 0xF1 / 255, green: 0xEE / 255, blue: 0xE8 / 255, alpha: 1).setFill()
    NSBezierPath(roundedRect: NSRect(x: 60, y: iconsY - 105, width: size.width - 120, height: 230), xRadius: 22, yRadius: 22).fill()

    // The arrow, between the icons (128 pt wide, so their edges are 64 pt from the center).
    let start = appX + 64 + 34, end = applicationsX - 64 - 34
    accent.setStroke()
    accent.setFill()
    let shaft = NSBezierPath()
    shaft.lineWidth = 6
    shaft.lineCapStyle = .round
    shaft.move(to: NSPoint(x: start, y: iconsY))
    shaft.line(to: NSPoint(x: end - 14, y: iconsY))
    shaft.stroke()
    let head = NSBezierPath()
    head.move(to: NSPoint(x: end + 4, y: iconsY))
    head.line(to: NSPoint(x: end - 20, y: iconsY - 15))
    head.line(to: NSPoint(x: end - 20, y: iconsY + 15))
    head.close()
    head.lineJoinStyle = .round
    head.lineWidth = 4
    head.fill()
    head.stroke()

    // The hint, under the icons' names.
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    let hint = NSAttributedString(string: "Drag Nems to Applications to install it", attributes: [
        .font: NSFont.systemFont(ofSize: 14, weight: .medium),
        .foregroundColor: secondary,
        .paragraphStyle: paragraph,
    ])
    // Drawn upright inside the flipped context.
    NSGraphicsContext.saveGraphicsState()
    let unflip = NSAffineTransform()
    unflip.translateX(by: 0, yBy: 352)
    unflip.scaleX(by: 1, yBy: -1)
    unflip.concat()
    hint.draw(in: NSRect(x: 0, y: -10, width: size.width, height: 24))
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try png.write(to: url)
}

let folder = URL(fileURLWithPath: CommandLine.arguments[0])
    .deletingLastPathComponent().deletingLastPathComponent()
    .appending(path: "Packaging/dmg", directoryHint: .isDirectory)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
try render(scale: 1, to: folder.appending(path: "background.png"))
try render(scale: 2, to: folder.appending(path: "background@2x.png"))
print("Wrote \(folder.path)/background.png and background@2x.png")
