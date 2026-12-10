import AppKit
import SwiftUI
import NemsProtocol
import NemsRemote

/// Workspace icons on disk: square PNGs in `NemsPaths.workspaceIcons`, named by their
/// content (`WorkspaceIcon.id`). The background server reads the same files to send them
/// to a paired phone, which keeps them until the id changes.
@MainActor
enum WorkspaceIconStore {
    /// Pixels on a side: sharp at the sidebar's size on Retina and on the phone.
    static let pixelSize = 128

    private static let cache = NSCache<NSString, NSImage>()

    static func url(for id: String) -> URL {
        NemsPaths.workspaceIcons.appending(path: "\(id).png")
    }

    static func image(for id: String) -> NSImage? {
        if let cached = cache.object(forKey: id as NSString) { return cached }
        guard WorkspaceIcon.isValidID(id), let image = NSImage(contentsOf: url(for: id)) else { return nil }
        cache.setObject(image, forKey: id as NSString)
        return image
    }

    /// Scales the picture into a square (keeping its shape) and saves it; returns its id.
    static func save(_ image: NSImage) throws -> String {
        guard let png = squarePNG(image) else { throw IconError.unreadable }
        let id = WorkspaceIcon.id(of: png)
        try FileManager.default.createDirectory(at: NemsPaths.workspaceIcons, withIntermediateDirectories: true)
        let file = url(for: id)
        if !FileManager.default.fileExists(atPath: file.path) {
            try png.write(to: file, options: .atomic)
        }
        return id
    }

    /// Deletes icon files no workspace uses anymore.
    static func removeUnused(keeping used: Set<String>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: NemsPaths.workspaceIcons, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "png" {
            let id = file.deletingPathExtension().lastPathComponent
            guard !used.contains(id) else { continue }
            try? FileManager.default.removeItem(at: file)
            cache.removeObject(forKey: id as NSString)
        }
    }

    private static func squarePNG(_ image: NSImage) -> Data? {
        guard image.size.width > 0, image.size.height > 0,
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixelSize, pixelsHigh: pixelSize,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ) else { return nil }
        bitmap.size = NSSize(width: pixelSize, height: pixelSize)
        let side = CGFloat(pixelSize)
        let scale = min(side / image.size.width, side / image.size.height)
        let drawn = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let rect = NSRect(x: (side - drawn.width) / 2, y: (side - drawn.height) / 2, width: drawn.width, height: drawn.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])
    }

    enum IconError: LocalizedError {
        case unreadable
        var errorDescription: String? { "That image couldn't be read." }
    }
}

/// Finds a website's icon: the largest one its page lists (Apple touch icons first),
/// else `/favicon.ico`.
enum FaviconFetcher {
    enum FetchError: LocalizedError {
        case badAddress
        case notFound
        var errorDescription: String? {
            switch self {
            case .badAddress: "That doesn't look like a website address."
            case .notFound: "No icon was found on that website."
            }
        }
    }

    static func fetch(from address: String) async throws -> NSImage {
        let page = try pageURL(address)
        var candidates: [URL] = []
        if let (data, response) = try? await session.data(from: page),
           let html = String(data: data.prefix(512 * 1024), encoding: .utf8) ?? String(data: data.prefix(512 * 1024), encoding: .isoLatin1) {
            // Relative links resolve against where redirects ended.
            candidates = iconLinks(in: html, base: response.url ?? page)
        }
        if let root = URL(string: "/favicon.ico", relativeTo: page)?.absoluteURL {
            candidates.append(root)
        }
        for url in candidates {
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = NSImage(data: data), image.isValid, image.size.width > 0 else { continue }
            return image
        }
        throw FetchError.notFound
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }()

    /// "example.com" or "localhost:3000" become https:// and http:// addresses.
    static func pageURL(_ address: String) throws -> URL {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw FetchError.badAddress }
        if !text.contains("://") {
            let local = text.hasPrefix("localhost") || text.hasPrefix("127.") || text.hasPrefix("0.0.0.0")
            text = (local ? "http://" : "https://") + text
        }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", url.host != nil else { throw FetchError.badAddress }
        return url
    }

    /// The page's `<link rel="…icon…">` addresses, best first.
    static func iconLinks(in html: String, base: URL) -> [URL] {
        guard let tag = try? NSRegularExpression(pattern: "<link\\b[^>]*>", options: [.caseInsensitive]) else { return [] }
        func attribute(_ name: String, in text: String) -> String? {
            let pattern = "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            for group in 1...3 {
                if let range = Range(match.range(at: group), in: text) { return String(text[range]) }
            }
            return nil
        }
        var found: [(url: URL, score: Int)] = []
        for match in tag.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let text = String(html[range])
            guard let rel = attribute("rel", in: text)?.lowercased(), rel.contains("icon"),
                  !rel.contains("mask-icon"),
                  let href = attribute("href", in: text),
                  let url = URL(string: href.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: base)?.absoluteURL else { continue }
            // Bigger is better, up to well past what's shown; touch icons are made to be shown square.
            let size = attribute("sizes", in: text)
                .flatMap { $0.lowercased().split(separator: "x").first.flatMap { Int($0) } } ?? 0
            let isSVG = url.pathExtension.lowercased() == "svg" || attribute("type", in: text)?.contains("svg") == true
            var score = min(size, 512)
            if rel.contains("apple-touch-icon") { score += 1000 }
            if isSVG { score += 600 }
            found.append((url, score))
        }
        return found.sorted { $0.score > $1.score }.map(\.url)
    }
}

/// A workspace's icon in the sidebar and elsewhere: its picture, or its colored initial.
struct WorkspaceBadge: View {
    @Environment(AppModel.self) private var model
    let workspace: Workspace
    var size: CGFloat = 26
    var cornerRadius: CGFloat = 7
    var fontSize: CGFloat = 12

    var body: some View {
        if let id = workspace.iconID, let image = WorkspaceIconStore.image(for: id) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
        } else {
            Text(workspace.initial)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: size, height: size)
                .background(Color(hex: model.color(for: workspace)), in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}
