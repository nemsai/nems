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

    func load() -> AppState {
        for candidate in [url, backupURL] {
            guard let data = try? Data(contentsOf: candidate) else { continue }
            do {
                let state = try JSONDecoder().decode(AppState.self, from: data)
                lastSaved = state
                return state
            } catch {
                logger.error("Could not read \(candidate.lastPathComponent): \(error.localizedDescription)")
            }
        }
        return AppState()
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
    /// it on every save cost a file copy per change.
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
