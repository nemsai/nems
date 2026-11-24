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
            try text.write(to: Self.noteFile(for: tab), atomically: true, encoding: .utf8)
            unsaved.remove(tab)
        } catch {
            logger.error("Could not save note: \(error.localizedDescription)")
        }
    }

    // MARK: - Archive

    /// Moves a closing tab's note to the archive. Empty notes are simply removed.
    func archive(tab: UUID, title: String, workspaceID: UUID?, workspaceName: String) {
        if unsaved.contains(tab) { save(tab) }
        let folder = Self.folder(for: tab)
        defer { notes[tab] = nil }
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
