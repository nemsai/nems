import Foundation

/// Writes a short commit message for a diff with the coding agent the tab runs (Claude
/// Code or Codex), run once on its own: the agent working in the terminal isn't
/// interrupted, and its conversation doesn't get the request.
nonisolated enum CommitMessageWriter {
    /// The agents that can write one, by catalog id.
    static let supportedAgents: Set<String> = ["claude", "codex"]

    enum Failure: LocalizedError {
        case notInstalled(String)
        case timedOut
        case failed(String)
        case empty

        var errorDescription: String? {
            switch self {
            case .notInstalled(let name): "Couldn't find \(name) to write the commit message."
            case .timedOut: "Writing the commit message took too long."
            case .failed(let detail): detail.isEmpty ? "Couldn't write a commit message." : "Couldn't write a commit message: \(detail)"
            case .empty: "The agent didn't suggest a message."
            }
        }
    }

    /// Diff text past this goes unread; the stat summary above it still names every file.
    static let diffLimit = 60_000

    static func prompt(diff: String) -> String {
        """
        Write a very short git commit message for the changes below, in the style of a \
        good GitHub commit title: one line, imperative mood ("Add", "Fix", "Remove"…), at \
        most 60 characters, no trailing period, no prefix like "feat:", no quotes or \
        Markdown. Reply with the message only.

        \(diff)
        """
    }

    /// The first real line of the agent's answer, without quotes, backticks or a label.
    static func cleaned(_ output: String) -> String? {
        let line = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && !$0.hasPrefix("```") }
        guard var message = line else { return nil }
        for label in ["Commit message:", "commit message:", "Message:"] where message.hasPrefix(label) {
            message = String(message.dropFirst(label.count)).trimmingCharacters(in: .whitespaces)
        }
        let wrappers: Set<Character> = ["`", "\"", "'", "“", "”"]
        while let first = message.first, let last = message.last, message.count > 1, wrappers.contains(first), wrappers.contains(last) {
            message = String(message.dropFirst().dropLast())
        }
        message = message.trimmingCharacters(in: .whitespaces)
        return message.isEmpty ? nil : message
    }

    static func write(agent: String, diff: String) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try run(agent: agent, prompt: prompt(diff: diff)) })
            }
        }
    }

    private static func run(agent: String, prompt: String) throws -> String {
        // An empty folder: nothing for the agent to look through, the diff is all it gets.
        let folder = FileManager.default.temporaryDirectory.appending(path: "nems-commit-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let answerFile = folder.appending(path: "answer.txt")

        let arguments: [String]
        switch agent {
        case "codex":
            arguments = ["codex", "exec", "--skip-git-repo-check", "--ephemeral", "--sandbox", "read-only",
                         "--color", "never", "--output-last-message", answerFile.path, "-"]
        default:
            // A small, fast model and no tools: this is one line of text.
            arguments = ["claude", "-p", "--model", "haiku", "--tools", "", "--no-session-persistence"]
        }

        var environment = ProcessInfo.processInfo.environment
        if let path = Git.loginShellPath { environment["PATH"] = path }
        // Not one of the user's sessions: no Nems hooks, no pane to report to.
        environment["NEMS_NO_AGENT_HOOKS"] = "1"
        environment.removeValue(forKey: "NEMS_PANE_ID")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = arguments
        process.currentDirectoryURL = folder
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            throw Failure.notInstalled(arguments[0])
        }
        input.fileHandleForWriting.write(Data(prompt.utf8))
        try? input.fileHandleForWriting.close()

        // Drain both pipes while it runs, so a chatty agent can't fill one and stall.
        var outputData = Data()
        var errorData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            outputData = output.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errorData = errors.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        if group.wait(timeout: .now() + 120) == .timedOut {
            process.terminate()
            throw Failure.timedOut
        }
        process.waitUntilExit()

        let errorText = String(decoding: errorData, as: UTF8.self)
        if process.terminationStatus == 127 { throw Failure.notInstalled(arguments[0]) }
        guard process.terminationStatus == 0 else {
            let detail = errorText.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
            throw Failure.failed(detail.trimmingCharacters(in: .whitespaces))
        }
        let answer = (try? String(contentsOf: answerFile, encoding: .utf8)) ?? String(decoding: outputData, as: UTF8.self)
        guard let message = cleaned(answer) else { throw Failure.empty }
        return message
    }
}
