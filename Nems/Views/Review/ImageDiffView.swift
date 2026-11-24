import AppKit
import ImageIO
import SwiftUI

/// A changed image in the Code panel: before and after, side by side, instead of
/// "Binary file".
struct ImageDiffView: View {
    let file: GitFileChange
    let root: String
    /// The diff's signature: it changes when the image does, which loads it again.
    let signature: Int

    @State private var loaded: Loaded?

    private struct Loaded {
        var key: Int
        var before: Version?
        var after: Version?
    }

    /// One side: the image, and what the caption says about it.
    private struct Version {
        var image: NSImage
        var data: Data
        var pixels: CGSize
    }

    private var key: Int {
        var hasher = Hasher()
        hasher.combine(file.path)
        hasher.combine(file.kind == .deleted)
        hasher.combine(signature)
        return hasher.finalize()
    }

    var body: some View {
        Group {
            if let loaded, loaded.key == key {
                content(loaded)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: key) { await load() }
    }

    @ViewBuilder
    private func content(_ loaded: Loaded) -> some View {
        switch (loaded.before, loaded.after) {
        case let (before?, after?):
            HStack(spacing: 0) {
                side("Before", before, isCurrent: false)
                Theme.hairline.frame(width: 1)
                side("After", after, isCurrent: true)
            }
        case let (before?, nil):
            side(file.kind == .deleted ? "Deleted" : "Before", before, isCurrent: false)
        case let (nil, after?):
            side(file.kind == .untracked || file.kind == .added ? "Added" : "After", after, isCurrent: true)
        case (nil, nil):
            Text("This image can't be shown: it may be too large, or in a format macOS doesn't read.")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
        }
    }

    private func side(_ title: String, _ version: Version, isCurrent: Bool) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.textPrimary)
                Text(caption(version))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            // Fit to the space, but never blown up past its own size.
            Image(nsImage: version.image)
                .resizable()
                .interpolation(version.pixels.width < 64 ? .none : .high)
                .aspectRatio(contentMode: .fit)
                .background(Checkerboard())
                .overlay(Rectangle().strokeBorder(Theme.border))
                .frame(maxWidth: version.image.size.width, maxHeight: version.image.size.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { if isCurrent { open() } }
                .help(isCurrent ? "Double-click to open" : "")
                .contextMenu {
                    Button("Copy Image") { copy(version) }
                    if isCurrent {
                        Button("Open") { open() }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    }
                }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func caption(_ version: Version) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: Int64(version.data.count), countStyle: .file)
        guard version.pixels.width > 0 else { return bytes }
        return "\(Int(version.pixels.width)) × \(Int(version.pixels.height)) · \(bytes)"
    }

    private var url: URL { URL(fileURLWithPath: root).appendingPathComponent(file.path) }

    private func open() {
        NSWorkspace.shared.open(url)
    }

    private func copy(_ version: Version) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([version.image])
    }

    private func load() async {
        let key = key
        let (before, after) = await Git.imageVersions(of: file, in: root)
        guard !Task.isCancelled else { return }
        // Sizes are read off the main thread; the images draw themselves when shown.
        let sizes = await Git.background { (before.flatMap(Self.pixelSize), after.flatMap(Self.pixelSize)) }
        guard !Task.isCancelled else { return }
        loaded = Loaded(key: key, before: Self.version(before, sizes.0), after: Self.version(after, sizes.1))
    }

    private static func version(_ data: Data?, _ pixels: CGSize?) -> Version? {
        guard let data, let image = NSImage(data: data), image.isValid else { return nil }
        return Version(image: image, data: data, pixels: pixels ?? .zero)
    }

    nonisolated private static func pixelSize(_ data: Data) -> CGSize? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// Grey squares behind an image, so its transparent parts show as transparent.
private struct Checkerboard: View {
    var body: some View {
        Canvas { context, size in
            let square: CGFloat = 8
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Color(white: 0.97)))
            for row in 0..<Int((size.height / square).rounded(.up)) {
                for column in 0..<Int((size.width / square).rounded(.up)) where (row + column).isMultiple(of: 2) {
                    context.fill(Path(CGRect(x: CGFloat(column) * square, y: CGFloat(row) * square, width: square, height: square)),
                                 with: .color(Color(white: 0.86)))
                }
            }
        }
    }
}
