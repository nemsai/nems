import Foundation

/// Photos pasted from a phone for an agent: files in the temporary folder whose paths go
/// into the pane, the way a dragged-in image does. Kept a week, then cleared.
enum PastedImages {
    struct Refused: LocalizedError {
        var errorDescription: String?
    }

    static let allowedExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic"]
    static let maximumSize = 12 * 1024 * 1024
    static let keepFor: TimeInterval = 7 * 24 * 3600

    static var folder: URL {
        FileManager.default.temporaryDirectory.appending(path: "nems-images", directoryHint: .isDirectory)
    }

    /// Writes the image and returns its file. The name has no spaces, so the pasted path
    /// needs no quoting.
    static func save(_ data: Data, fileExtension: String, now: Date = Date()) throws -> URL {
        let ext = fileExtension.lowercased()
        guard allowedExtensions.contains(ext) else { throw Refused(errorDescription: "Only photos can be pasted.") }
        guard !data.isEmpty, data.count <= maximumSize else { throw Refused(errorDescription: "That image is too large to paste.") }
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        clearOld(now: now)
        let stamp = now.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)", timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        let file = folder.appending(path: "image-\(stamp)-\(UUID().uuidString.prefix(4).lowercased()).\(ext)")
        try data.write(to: file, options: .atomic)
        return file
    }

    private static func clearOld(now: Date) {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files {
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > keepFor { try? manager.removeItem(at: file) }
        }
    }
}
