import Foundation
import NemsProtocol
import Observation
import os

/// One tab's Markdown note: `notes/<tab id>/note.md`, with pasted images in `assets/`.
///
/// When a tab closes its note is archived, not deleted: the folder moves to
/// `notes/archive/<tab id>/` together with a small `meta.json` (title, workspace, dates),
/// which the Notes Archive window lists.
@Observable
final class NoteStore {
    static let shared = NoteStore()

    /// Note text per tab, loaded on first use.
    private(set) var notes: [UUID: String] = [:]
    /// Tabs whose latest text is not on disk yet.
    private(set) var unsaved: Set<UUID> = []
    /// Archived notes, newest first.
    private(set) var archive: [ArchivedNote] = []

    @ObservationIgnored private var pendingSaves: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private let logger = Logger(subsystem: "dev.nems", category: "notes")
    @ObservationIgnored private let fileManager = FileManager.default

    struct ArchivedNote: Codable, Identifiable, Equatable {
        /// The tab the note belonged to; also its folder name.
        var id: UUID
        var tabTitle: String
        var workspaceID: UUID?
        var workspaceName: String
        var archivedAt: Date
        /// Kept in memory for search and preview; not stored in meta.json.
        var text: String = ""

        private enum CodingKeys: String, CodingKey {
            case id, tabTitle, workspaceID, workspaceName, archivedAt
        }
    }

    private init() {
        loadArchive()
    }

    // MARK: - Locations

    static var root: URL {
        let url = NemsPaths.dataDirectory.appending(path: "notes", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static var archiveRoot: URL {
        let url = root.appending(path: "archive", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func folder(for tab: UUID) -> URL {
        root.appending(path: tab.uuidString, directoryHint: .isDirectory)
    }

    /// Where the tab's pasted images go; created on demand.
    static func assetsFolder(for tab: UUID) -> URL {
        let url = folder(for: tab).appending(path: "assets", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func noteFile(for tab: UUID) -> URL {
        folder(for: tab).appending(path: "note.md")
    }

    // MARK: - Editing

    func text(for tab: UUID) -> String {
        if let text = notes[tab] { return text }
        let text = (try? String(contentsOf: Self.noteFile(for: tab), encoding: .utf8)) ?? ""
        notes[tab] = text
        return text
    }

    func hasNote(_ tab: UUID) -> Bool {
        !text(for: tab).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Records an edit and saves it shortly after typing pauses.
    func update(_ tab: UUID, text: String) {
        guard notes[tab] != text else { return }
        notes[tab] = text
        unsaved.insert(tab)
        pendingSaves[tab]?.cancel()
        pendingSaves[tab] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.save(tab)
        }
    }

    /// Writes every pending note now, e.g. when the app quits.
    func saveAll() {
        for tab in unsaved { save(tab) }
    }

    private func save(_ tab: UUID) {
        pendingSaves[tab]?.cancel()
        pendingSaves[tab] = nil
        guard let text = notes[tab] else { return }
        do {
            try fileManager.createDirectory(at: Self.folder(for: tab), withIntermediateDirectories: true)
            keepVersionIfNeeded(of: tab, before: text)
            try text.write(to: Self.noteFile(for: tab), atomically: true, encoding: .utf8)
            unsaved.remove(tab)
        } catch {
            logger.error("Could not save note: \(error.localizedDescription)")
        }
    }

    // MARK: - Earlier versions

    /// A copy of a note from before a later save (`notes/<tab>/versions/`).
    struct Version: Identifiable, Equatable {
        var id: URL { url }
        let url: URL
        let savedAt: Date
        /// The first line with text, to tell versions apart in the menu.
        let preview: String
    }

    /// Versions per tab, newest first; read from disk on first use.
    @ObservationIgnored private var versionCache: [UUID: [Version]] = [:]
    /// Bumped when a version is kept, so menus listing them refresh (the cache itself is
    /// filled while views read it).
    private var versionsRevision = 0
    /// At most one routine copy this often; a save that removes much of the note always
    /// keeps the text it replaces.
    private static let versionInterval: TimeInterval = 10 * 60
    private static let versionLimit = 30

    private static func versionsFolder(for tab: UUID) -> URL {
        folder(for: tab).appending(path: "versions", directoryHint: .isDirectory)
    }

    private static let versionName: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss.SSS"
        return formatter
    }()

    func versions(for tab: UUID) -> [Version] {
        _ = versionsRevision
        if let cached = versionCache[tab] { return cached }
        let files = (try? fileManager.contentsOfDirectory(at: Self.versionsFolder(for: tab), includingPropertiesForKeys: nil)) ?? []
        let versions = files.compactMap { url -> Version? in
            guard url.pathExtension == "md", let date = Self.versionName.date(from: url.deletingPathExtension().lastPathComponent) else { return nil }
            let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            return Version(url: url, savedAt: date, preview: Self.preview(of: text))
        }
        .sorted { $0.savedAt > $1.savedAt }
        versionCache[tab] = versions
        return versions
    }

    /// Before the note on disk is replaced by `newText`: keeps a copy of it when the save
    /// removes much of it (a slip, or a bug, should never cost the note), and otherwise
    /// every ten minutes of editing.
    private func keepVersionIfNeeded(of tab: UUID, before newText: String) {
        guard let old = try? String(contentsOf: Self.noteFile(for: tab), encoding: .utf8),
              !old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, old != newText else { return }
        let removesMuch = newText.count < old.count / 2 || newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let latest = versions(for: tab).first
        guard removesMuch || latest.map({ Date().timeIntervalSince($0.savedAt) > Self.versionInterval }) ?? true else { return }
        if let latest, (try? String(contentsOf: latest.url, encoding: .utf8)) == old { return }
        keepVersion(old, of: tab)
    }

    private func keepVersion(_ text: String, of tab: UUID) {
        let folder = Self.versionsFolder(for: tab)
        let now = Date()
        let url = folder.appending(path: Self.versionName.string(from: now) + ".md")
        do {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Could not keep a note version: \(error.localizedDescription)")
            return
        }
        var list = versions(for: tab)
        list.insert(Version(url: url, savedAt: now, preview: Self.preview(of: text)), at: 0)
        for old in list.dropFirst(Self.versionLimit) { try? fileManager.removeItem(at: old.url) }
        versionCache[tab] = Array(list.prefix(Self.versionLimit))
        versionsRevision += 1
    }

    /// Puts an earlier version back. What the note says now is kept as a version first,
    /// so this can be taken back too (and ⌘Z in the note undoes it).
    func restore(_ version: Version, of tab: UUID) {
        guard let text = try? String(contentsOf: version.url, encoding: .utf8) else { return }
        let current = self.text(for: tab)
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, current != text {
            keepVersion(current, of: tab)
        }
        update(tab, text: text)
        save(tab)
    }

    private static func preview(of text: String) -> String {
        let line = text.split(separator: "\n").lazy
            .map { $0.replacingOccurrences(of: #"^[\s#>*+-]*(\[[ xX]\])?\s*"#, with: "", options: .regularExpression) }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "Empty"
        return line.count > 40 ? String(line.prefix(40)) + "…" : line
    }

    // MARK: - Archive

    /// Moves a closing tab's note to the archive. Empty notes are simply removed.
    func archive(tab: UUID, title: String, workspaceID: UUID?, workspaceName: String) {
        if unsaved.contains(tab) { save(tab) }
        let folder = Self.folder(for: tab)
        defer {
            notes[tab] = nil
            versionCache[tab] = nil
        }
        guard fileManager.fileExists(atPath: folder.path) else { return }
        guard hasNote(tab) else {
            try? fileManager.removeItem(at: folder)
            return
        }
        let target = Self.archiveRoot.appending(path: tab.uuidString, directoryHint: .isDirectory)
        try? fileManager.removeItem(at: target)
        do {
            try fileManager.moveItem(at: folder, to: target)
            var entry = ArchivedNote(id: tab, tabTitle: title, workspaceID: workspaceID, workspaceName: workspaceName, archivedAt: Date())
            let meta = try JSONEncoder.archive.encode(entry)
            try meta.write(to: target.appending(path: "meta.json"), options: .atomic)
            entry.text = (try? String(contentsOf: target.appending(path: "note.md"), encoding: .utf8)) ?? ""
            archive.insert(entry, at: 0)
        } catch {
            logger.error("Could not archive note: \(error.localizedDescription)")
        }
    }

    /// Brings an archived note back as the note of `newTab` (reopening a closed tab, or
    /// "Reopen in New Tab" from the archive).
    func restore(_ archivedTab: UUID, to newTab: UUID) {
        let source = Self.archiveRoot.appending(path: archivedTab.uuidString, directoryHint: .isDirectory)
        guard fileManager.fileExists(atPath: source.path) else { return }
        let target = Self.folder(for: newTab)
        try? fileManager.removeItem(at: target)
        do {
            try fileManager.moveItem(at: source, to: target)
            try? fileManager.removeItem(at: target.appending(path: "meta.json"))
            archive.removeAll { $0.id == archivedTab }
            notes[newTab] = nil
            versionCache[newTab] = nil
        } catch {
            logger.error("Could not restore note: \(error.localizedDescription)")
        }
    }

    func deleteArchived(_ id: UUID) {
        try? fileManager.removeItem(at: Self.archiveRoot.appending(path: id.uuidString, directoryHint: .isDirectory))
        archive.removeAll { $0.id == id }
    }

    /// Folder an archived note's images live in, for previews.
    static func archivedFolder(_ id: UUID) -> URL {
        archiveRoot.appending(path: id.uuidString, directoryHint: .isDirectory)
    }

    private func loadArchive() {
        let folders = (try? fileManager.contentsOfDirectory(at: Self.archiveRoot, includingPropertiesForKeys: nil)) ?? []
        archive = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: "meta.json")),
                  var entry = try? JSONDecoder.archive.decode(ArchivedNote.self, from: data) else { return nil }
            entry.text = (try? String(contentsOf: folder.appending(path: "note.md"), encoding: .utf8)) ?? ""
            return entry
        }
        .sorted { $0.archivedAt > $1.archivedAt }
    }
}

private extension JSONEncoder {
    static let archive: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()
}

private extension JSONDecoder {
    static let archive: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
