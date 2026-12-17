import Foundation
import NemsProtocol
import os

/// Saves `AppState` to `state.json` after every change: debounced, atomic, with the
/// previous good file kept as a backup.
final class StateStore {
    private let url: URL
    private var backupURL: URL { url.appendingPathExtension("bak") }
    private var pendingSave: Task<Void, Never>?
    private var lastSaved: AppState?
    private let logger = Logger(subsystem: "dev.nems", category: "state")

    init(url: URL = NemsPaths.state) {
        self.url = url
    }

    /// Never loses a file it can't read (say, one written by a newer build): it is kept
    /// aside as `state.json.unreadable-<date>`, and the backup is only ever replaced by a
    /// file that loaded, so starting empty can't overwrite the last good state.
    func load() -> AppState {
        let fileManager = FileManager.default
        for candidate in [url, backupURL] {
            guard fileManager.fileExists(atPath: candidate.path) else { continue }
            do {
                let data = try Data(contentsOf: candidate)
                let state = try JSONDecoder().decode(AppState.self, from: data)
                lastSaved = state
                // Only a main file that loaded may become the backup on the first save.
                if candidate != url { didBackUp = true }
                return state
            } catch {
                logger.error("Could not read \(candidate.lastPathComponent): \(error.localizedDescription)")
                if candidate == url { keepAside(candidate) }
            }
        }
        // Nothing loaded: leave the backup as it is.
        didBackUp = true
        return AppState()
    }

    private func keepAside(_ file: URL) {
        let stamp = ISO8601DateFormatter().string(from: .now).replacingOccurrences(of: ":", with: "-")
        let aside = file.deletingLastPathComponent()
            .appending(path: "\(file.lastPathComponent).unreadable-\(stamp)")
        do {
            try FileManager.default.copyItem(at: file, to: aside)
            logger.error("Kept the unreadable state as \(aside.lastPathComponent)")
        } catch {
            logger.error("Could not keep the unreadable state: \(error.localizedDescription)")
        }
    }

    /// Schedules a save; bursts of changes are written once.
    func scheduleSave(_ state: AppState) {
        pendingSave?.cancel()
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.write(state)
        }
    }

    /// Writes immediately, e.g. when the app quits.
    func saveNow(_ state: AppState) {
        pendingSave?.cancel()
        write(state, waiting: true)
    }

    /// Writes happen here, in order: off the main thread, except when quitting.
    private let writer = DispatchQueue(label: "dev.nems.state", qos: .utility)
    /// The file the app started with becomes the backup once, on the first save: copying
    /// it on every save cost a file copy per change. Set from the start when that file
    /// didn't load (see `load`), so a bad file never replaces a good backup.
    private var didBackUp = false

    private func write(_ state: AppState, waiting: Bool = false) {
        guard state != lastSaved else { return }
        let data: Data
        do {
            // Compact, unsorted: encoding is the part that has to run on the main thread
            // (the model types are main-actor), so it's kept as cheap as it gets.
            data = try JSONEncoder().encode(state)
        } catch {
            logger.error("Could not save state: \(error.localizedDescription)")
            return
        }
        lastSaved = state
        let url = url, backupURL = backupURL, logger = logger
        let backUp = !didBackUp
        didBackUp = true
        let work: @Sendable () -> Void = {
            let fileManager = FileManager.default
            // The file from launch parsed fine, so it becomes the backup.
            if backUp, fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: backupURL)
                try? fileManager.copyItem(at: url, to: backupURL)
            }
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                logger.error("Could not save state: \(error.localizedDescription)")
            }
        }
        if waiting { writer.sync(execute: work) } else { writer.async(execute: work) }
    }
}
