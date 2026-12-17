import Foundation
import Darwin
import NemsProtocol
import NemsRemote

/// Entry point for the background server process (`Nems --server`).
public enum NemsServerMain {
    public static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        // The server outlives the app and its terminal; a hangup must not stop it.
        signal(SIGHUP, SIG_IGN)

        // Exactly one server per user: the lock is held for the life of the process.
        let lockFD = open(NemsPaths.serverLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            exit(0)
        }

        redirectOutput(to: NemsPaths.serverLog)
        log("Nems server starting, pid \(getpid())")

        let isCopy = ProcessInfo.processInfo.environment["NEMS_DATA_DIR"] != nil
        let server = NemsServer(
            socketPath: NemsPaths.socket.path,
            shellIntegrationDirectory: NemsPaths.shellIntegration,
            scrollbackDirectory: NemsPaths.dataDirectory.appending(path: "scrollback", directoryHint: .isDirectory),
            historyIndexPath: NemsPaths.dataDirectory.appending(path: "history-index.sqlite"),
            remoteDirectory: NemsPaths.dataDirectory.appending(path: "remote", directoryHint: .isDirectory),
            // A copy with its own data leaves the real one's port and Bonjour name alone.
            remotePort: isCopy ? nil : PairingInvitation.defaultPort,
            advertisesAsThisMac: !isCopy,
            privateDirectory: NemsPaths.dataDirectory,
            scheduledDirectory: NemsPaths.dataDirectory.appending(path: "scheduled", directoryHint: .isDirectory),
            tasksDirectory: NemsPaths.dataDirectory
        )
        do {
            try server.start()
        } catch {
            log("Could not listen: \(error)")
            exit(1)
        }

        // SIGTERM ("Quit and stop all sessions", logout) hangs up every session cleanly.
        signal(SIGTERM, SIG_IGN)
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminate.setEventHandler {
            log("SIGTERM received, stopping sessions")
            server.stop()
            exit(0)
        }
        terminate.resume()
        withExtendedLifetime((server, terminate)) {
            dispatchMain()
        }
    }

    private static func redirectOutput(to url: URL) {
        let fd = open(url.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        dup2(fd, STDOUT_FILENO)
        dup2(fd, STDERR_FILENO)
        close(fd)
        let devNull = open("/dev/null", O_RDONLY)
        if devNull >= 0 {
            dup2(devNull, STDIN_FILENO)
            close(devNull)
        }
    }

    private static func log(_ message: String) {
        let line = "[\(Date().formatted(.iso8601))] \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
