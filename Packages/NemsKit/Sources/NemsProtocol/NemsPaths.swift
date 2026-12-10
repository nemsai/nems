import Foundation

#if os(macOS)
/// File locations shared by the app and the background server (on the Mac only; the
/// iPhone and iPad app keeps its own data).
public enum NemsPaths {
    /// `~/Library/Application Support/Nems`, created on first access.
    /// `NEMS_DATA_DIR` overrides it, which keeps tests away from the real data.
    public static var dataDirectory: URL {
        let url: URL
        if let override = ProcessInfo.processInfo.environment["NEMS_DATA_DIR"], !override.isEmpty {
            url = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            url = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/Nems", directoryHint: .isDirectory)
        }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Unix socket the server listens on.
    public static var socket: URL { dataDirectory.appending(path: "server.sock") }

    /// Held with `flock` by the running server so only one instance exists.
    public static var serverLock: URL { dataDirectory.appending(path: "server.lock") }

    public static var serverLog: URL { dataDirectory.appending(path: "server.log") }

    /// Saved workspaces, tabs and layouts.
    public static var state: URL { dataDirectory.appending(path: "state.json") }

    /// Shell integration scripts, and the `bin` folder Nems puts on every session's PATH.
    public static var shellIntegration: URL {
        dataDirectory.appending(path: "shell-integration", directoryHint: .isDirectory)
    }

    /// Nems' own commands (`nems`, and the `claude` that adds Nems' hooks).
    public static var bin: URL { shellIntegration.appending(path: "bin", directoryHint: .isDirectory) }

    /// Workspace icons, as PNG files named by their content (`WorkspaceIcon.id`).
    public static var workspaceIcons: URL {
        dataDirectory.appending(path: "workspace-icons", directoryHint: .isDirectory)
    }
}
#endif
