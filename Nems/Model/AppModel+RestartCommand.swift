import AppKit
import NemsProtocol

/// "Restart Command": stops what a pane's shell is running (a dev server, a watcher)
/// with ⌃C, and types the same command line again at the next prompt.
extension AppModel {
    /// The command a pane's shell is running, when it can be restarted: the shell has
    /// Nems' integration (so the command line and the prompt are known), and it isn't a
    /// coding agent, which ⌃C wouldn't stop and a restart would cut off mid-conversation.
    func restartableCommand(_ paneID: UUID) -> ShellCommand? {
        guard let terminal = registry.existingTerminal(paneID),
              let command = terminal.shell?.runningCommand,
              registry.detectedAgents[paneID] == nil,
              !restartingCommands.contains(paneID) else { return nil }
        return command
    }

    /// "Restart “npm run dev”" for menus; nil when there's nothing to restart.
    func restartCommandTitle(_ paneID: UUID) -> String? {
        guard let command = restartableCommand(paneID) else { return nil }
        let line = command.command.replacingOccurrences(of: "\n", with: " ")
        let short = line.count > 32 ? line.prefix(31) + "…" : Substring(line)
        return "Restart “\(short)”"
    }

    func restartCommand(_ paneID: UUID) {
        guard let terminal = registry.existingTerminal(paneID), let running = restartableCommand(paneID) else { return }
        var line = running.command
        // A line that changed folder (`cd web && npm run dev`) left the shell there: start
        // from where the command first started.
        if let start = running.directory, let current = terminal.currentDirectory,
           (start as NSString).standardizingPath != (current as NSString).standardizingPath {
            line = "cd '\(start.replacingOccurrences(of: "'", with: #"'\''"#))' && " + line
        }
        restartingCommands.insert(paneID)
        terminal.commandForPrompt = line
        ServerClient.shared.write(Data([0x03]), to: paneID)
        Task { @MainActor [weak self] in
            // Programs that shut down cleanly on ⌃C get a few seconds, then a second ⌃C
            // (some ask for one), then a few more.
            for attempt in 0..<2 {
                let started = ContinuousClock.now
                while terminal.commandForPrompt == line, ContinuousClock.now - started < .seconds(4) {
                    try? await Task.sleep(for: .milliseconds(100))
                }
                guard terminal.commandForPrompt == line else { break }
                if attempt == 0 { ServerClient.shared.write(Data([0x03]), to: paneID) }
            }
            guard let self else { return }
            if terminal.commandForPrompt == line {
                // It didn't stop: leave it running rather than type into it.
                terminal.commandForPrompt = nil
                NSSound.beep()
            }
            self.restartingCommands.remove(paneID)
        }
    }
}
