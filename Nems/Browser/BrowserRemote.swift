import AppKit
import NemsRemote
import WebKit

/// The phone's view of a browser pane: pictures of the page, and taps, scrolls and
/// typing sent back (spec 6.1, "phone screenshot of a browser pane").
extension BrowserPane {
    func perform(_ action: RemoteBrowserAction) async throws {
        switch action {
        case .tap(let x, let y):
            try await automation("tapAt(x, y)", ["x": x.clamped, "y": y.clamped])
            await settle(timeout: .seconds(5))
        case .scroll(let x, let y, let dx, let dy):
            try await automation("scrollAt(x, y, dx, dy)", ["x": x.clamped, "y": y.clamped, "dx": dx, "dy": dy])
            // The picture that answers it is taken from the screen: let the page draw
            // the scroll first, or the phone sees the old one and snaps back.
            try? await Task.sleep(for: .milliseconds(150))
        case .text(let text):
            try await automation("insertText(text)", ["text": text])
        case .key(let key):
            try await automation("press(key, null)", ["key": key])
            await settle(timeout: .seconds(5))
        case .open(let address):
            guard Self.address(from: address) != nil else { throw BrowserError("“\(address)” isn't an address.") }
            load(address)
            try? await waitUntilLoaded(timeout: .seconds(8))
        case .back:
            webView.goBack()
            await settle(timeout: .seconds(8))
        case .forward:
            webView.goForward()
            await settle(timeout: .seconds(8))
        case .reload:
            reload()
            await settle(timeout: .seconds(8))
        case .fit(let width, let height):
            let changed = phoneSize != CGSize(width: width, height: height)
            fitForPhone(CGSize(width: width, height: height))
            // The page lays itself out again at the new size before the picture.
            if changed { try? await Task.sleep(for: .milliseconds(400)) }
        case .unfit:
            fitForPhone(nil)
        }
    }

    /// The visible page as a JPEG at most `maxWidth` pixels wide; without the picture
    /// when it's the one the phone has (`after`).
    func remoteFrame(paneID: UUID, maxWidth: Int, after: String?) async throws -> RemoteBrowserFrame {
        let configuration = WKSnapshotConfiguration()
        configuration.afterScreenUpdates = false
        let width = webView.bounds.width
        let height = webView.bounds.height
        let target = min(Double(max(maxWidth, 320)), 2000)
        // In points: no more than the pixels the phone asked for on this screen's scale.
        let scale = webView.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if width > 0 { configuration.snapshotWidth = NSNumber(value: min(width, target / scale)) }
        var jpeg: Data?
        if let image = try? await webView.takeSnapshot(configuration: configuration) {
            jpeg = Self.jpeg(image, maxWidth: target)
        }
        let imageID = jpeg.map(Self.fingerprint) ?? "none"
        let editing = (try? await automation("isEditing()")) as? Bool ?? false
        return RemoteBrowserFrame(
            paneID: paneID,
            url: url?.absoluteString ?? "",
            title: title,
            isLoading: isLoading,
            canGoBack: canGoBack,
            canGoForward: canGoForward,
            imageID: imageID,
            image: imageID == after ? nil : jpeg,
            viewportWidth: width,
            viewportHeight: height,
            isEditing: editing,
            driver: driver
        )
    }

    /// The cookies a request from this pane to `address` would send: for the phone's
    /// browser, so it's signed in like the pane when it follows an agent here.
    func cookies(for address: String) async -> [RemoteCookie] {
        guard let target = URL(string: address), let host = target.host()?.lowercased() else { return [] }
        let path = target.path.isEmpty ? "/" : target.path
        let isSecure = target.scheme?.lowercased() == "https" || host == "localhost" || host == "127.0.0.1"
        let now = Date()
        return await webView.configuration.websiteDataStore.httpCookieStore.allCookies().filter { cookie in
            let domain = cookie.domain.lowercased()
            let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
            let domainMatches = host == bare || (domain.hasPrefix(".") && host.hasSuffix("." + bare))
            let pathMatches = path.hasPrefix(cookie.path) || cookie.path.isEmpty
            let current = cookie.expiresDate.map { $0 > now } ?? true
            return domainMatches && pathMatches && current && (!cookie.isSecure || isSecure)
        }.map { cookie in
            RemoteCookie(name: cookie.name, value: cookie.value, domain: cookie.domain, path: cookie.path, expires: cookie.expiresDate,
                         isSecure: cookie.isSecure, isHTTPOnly: cookie.isHTTPOnly,
                         sameSite: cookie.sameSitePolicy.map { $0 == .sameSiteStrict ? "Strict" : "Lax" })
        }
    }

    private static func jpeg(_ image: NSImage, maxWidth: Double) -> Data? {
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil), source.width > 0 else { return nil }
        let scale = min(1, maxWidth / Double(source.width))
        let width = max(1, Int(Double(source.width) * scale))
        let height = max(1, Int(Double(source.height) * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.7])
    }

    /// FNV-1a over the bytes: the same page gives the same JPEG, so the same id.
    private static func fingerprint(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 0x100_0000_01b3
        }
        return String(hash, radix: 36) + "-\(data.count)"
    }
}

private extension Double {
    var clamped: Double { Swift.min(1, Swift.max(0, self)) }
}
