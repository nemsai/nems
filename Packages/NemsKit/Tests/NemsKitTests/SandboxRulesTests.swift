import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

/// Read limits and user rules of the sandbox (spec 5.1), checked against the real macOS
/// sandbox: every expectation runs `sandbox-exec` and also asks the evaluator Nems uses
/// for "allow this", so the two can't drift apart.
@Suite struct SandboxRulesTests {
    // MARK: - Pure logic

    @Test func workspaceRulesReplaceGroupRulesForTheSamePath() {
        let group = [SandboxRule(path: ".env", access: .blocked), SandboxRule(path: "~/shared", access: .readOnly)]
        let workspace = [SandboxRule(path: "~/shared", access: .readWrite), SandboxRule(path: "dist", access: .readOnly)]
        let merged = SandboxRule.merged(group, workspace) ?? []
        #expect(merged.map(\.path) == [".env", "~/shared", "dist"])
        #expect(merged.first { $0.path == "~/shared" }?.access == .readWrite)
        #expect(SandboxRule.merged(nil, nil) == nil)
        #expect(SandboxRule.merged(group, nil) == group)
    }

    @Test func relativeAndAbsoluteRules() {
        #expect(SandboxRule(path: ".env", access: .blocked).isRelative)
        #expect(SandboxRule(path: "config/secrets", access: .blocked).isRelative)
        #expect(!SandboxRule(path: "~/shared", access: .readOnly).isRelative)
        #expect(!SandboxRule(path: "/opt/data", access: .readOnly).isRelative)
        #expect(SandboxRule(path: "**/.env*", access: .blocked).isPattern)
    }

    @Test func globsBecomeRegularExpressions() {
        func matches(_ glob: String, _ path: String) -> Bool {
            path.range(of: "^" + SandboxProfile.globToRegex(glob) + "$", options: .regularExpression) != nil
        }
        #expect(matches("*.secret", "a.secret"))
        #expect(!matches("*.secret", "dir/a.secret"))
        #expect(matches("**/*.secret", "a.secret"))
        #expect(matches("**/*.secret", "dir/deeper/a.secret"))
        #expect(matches("**/.env*", ".env.local"))
        #expect(matches("logs/**", "logs/2026/app.log"))
        #expect(!matches(".env", "xenv"))
    }

    @Test func moreSpecificRulesComeLast() {
        let policy = SandboxPolicy(workspace: "/tmp/w", writablePaths: [], network: .open, allowedHosts: [], rules: [
            SandboxRule(path: "**/.env", access: .blocked),
            SandboxRule(path: "data/public", access: .readWrite),
            SandboxRule(path: "data", access: .blocked),
        ])
        let ordered = SandboxProfile.orderedRules(policy)
        #expect(ordered.map(\.access) == [.blocked, .readWrite, .blocked])
        #expect(ordered.last?.pattern != nil)
        #expect(ordered[0].path?.hasSuffix("/data") == true)
        #expect(ordered[1].path?.hasSuffix("/data/public") == true)
    }

    // MARK: - Against the real sandbox

    @Test func everywhereReadsStillLimitWrites() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [])
            try expect(policy, [
                (root.workspace + "/file.txt", true, true),
                (root.outside + "/file.txt", true, false),
            ])
        }
    }

    @Test func allowedOnlyBlocksReadsOutsideTheFolder() throws {
        try withFolders { root in
            let policy = SandboxPolicy(
                workspace: root.workspace,
                writablePaths: [root.writable],
                network: .open,
                allowedHosts: [],
                readAccess: .allowedOnly,
                readablePaths: [root.readable]
            )
            try expect(policy, [
                (root.workspace + "/file.txt", true, true),
                (root.workspace + "/nested/deep.txt", true, true),
                (root.outside + "/file.txt", false, false),
                (root.readable + "/file.txt", true, false),
                (root.writable + "/file.txt", true, true),
            ])
        }
    }

    @Test func allowedOnlyStillRunsTools() throws {
        try withFolders { root in
            // git stops when it may not read ~/.gitconfig: the app's defaults list it.
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], readAccess: .allowedOnly, readablePaths: [NSHomeDirectory() + "/.gitconfig", NSHomeDirectory() + "/.config"])
            let output = try run(policy, script: "/bin/ls / >/dev/null && echo ls-ok; /usr/bin/git --version >/dev/null && echo git-ok; cd '\(root.workspace)' && pwd >/dev/null && echo cd-ok")
            #expect(output.contains("ls-ok"))
            #expect(output.contains("git-ok"))
            #expect(output.contains("cd-ok"))
        }
    }

    @Test func writesAnywhereStillFollowTheRules() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], writeAccess: .everywhere, rules: [
                SandboxRule(path: root.shared, access: .readOnly),
                SandboxRule(path: ".env", access: .blocked),
            ])
            try expect(policy, [
                (root.outside + "/file.txt", true, true),
                (root.workspace + "/file.txt", true, true),
                (root.shared + "/notes.txt", true, false),
                (root.workspace + "/.env", false, false),
            ])
        }
    }

    @Test func readsLimitedButWritesAnywhere() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], readAccess: .allowedOnly, writeAccess: .everywhere)
            try expect(policy, [
                (root.workspace + "/file.txt", true, true),
                (root.outside + "/file.txt", false, true),
            ])
        }
    }

    @Test func extraReadablePathsStayReadable() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], readAccess: .allowedOnly)
            try expect(policy, extraReadable: [root.readable], [
                (root.readable + "/file.txt", true, false),
                (root.outside + "/file.txt", false, false),
            ])
        }
    }

    @Test func relativeRulesApplyInsideTheFolder() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], rules: [
                SandboxRule(path: "dist", access: .readOnly),
                SandboxRule(path: ".env", access: .blocked),
            ])
            try expect(policy, [
                (root.workspace + "/dist/bundle.js", true, false),
                (root.workspace + "/.env", false, false),
                (root.workspace + "/file.txt", true, true),
            ])
        }
    }

    @Test func patternsMatchAtAnyDepth() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], rules: [
                SandboxRule(path: "**/*.secret", access: .blocked),
                SandboxRule(path: "logs/*.log", access: .readOnly),
            ])
            try expect(policy, [
                (root.workspace + "/top.secret", false, false),
                (root.workspace + "/a/b/c/deep.secret", false, false),
                (root.workspace + "/a/b/c/plain.txt", true, true),
                (root.workspace + "/logs/app.log", true, false),
                (root.workspace + "/logs/old/app.log", true, true),
            ])
        }
    }

    @Test func absoluteRulesApplyToOtherFolders() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], readAccess: .allowedOnly, rules: [
                SandboxRule(path: root.shared, access: .readWrite),
                SandboxRule(path: root.readable, access: .readOnly),
                SandboxRule(path: root.tilde(root.writable), access: .readWrite),
            ])
            try expect(policy, [
                (root.shared + "/notes.txt", true, true),
                (root.readable + "/file.txt", true, false),
                (root.writable + "/file.txt", true, true),
                (root.outside + "/file.txt", false, false),
            ])
        }
    }

    @Test func blockedRulesBeatTheFolderItself() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [root.shared], network: .open, allowedHosts: [], rules: [
                SandboxRule(path: root.shared + "/private", access: .blocked),
            ])
            try expect(policy, [
                (root.shared + "/private/key.pem", false, false),
                (root.shared + "/open.txt", true, true),
            ])
        }
    }

    @Test func deeperRulesWin() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], rules: [
                SandboxRule(path: "data/public", access: .readWrite),
                SandboxRule(path: "data", access: .blocked),
            ])
            try expect(policy, [
                (root.workspace + "/data/private.csv", false, false),
                (root.workspace + "/data/public/report.csv", true, true),
            ])
        }
    }

    @Test func patternsBeatFolderRules() throws {
        try withFolders { root in
            let policy = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [], rules: [
                SandboxRule(path: "dist", access: .readWrite),
                SandboxRule(path: "**/.env", access: .blocked),
            ])
            try expect(policy, [
                (root.workspace + "/dist/.env", false, false),
                (root.workspace + "/dist/app.js", true, true),
            ])
        }
    }

    @Test func evaluatorMatchesTheSandboxForMixedRules() throws {
        try withFolders { root in
            let policy = SandboxPolicy(
                workspace: root.workspace,
                writablePaths: [root.writable],
                network: .open,
                allowedHosts: [],
                readAccess: .allowedOnly,
                readablePaths: [root.readable],
                rules: [
                    SandboxRule(path: "build", access: .readOnly),
                    SandboxRule(path: "build/cache", access: .readWrite),
                    SandboxRule(path: "**/*.key", access: .blocked),
                    SandboxRule(path: root.shared, access: .readOnly),
                    SandboxRule(path: root.writable + "/locked", access: .readOnly),
                ]
            )
            let paths = [
                "/file.txt", "/build/out.o", "/build/cache/c.bin", "/build/cache/x.key", "/src/main.key",
            ].map { root.workspace + $0 } + [
                root.shared + "/a.txt", root.writable + "/w.txt", root.writable + "/locked/l.txt",
                root.readable + "/r.txt", root.outside + "/o.txt",
            ]
            let actual = try probe(policy, paths: paths)
            for path in paths {
                let predicted = SandboxProfile.access(to: path, under: policy)
                #expect(actual[path]?.read == predicted.read, "read \(path)")
                #expect(actual[path]?.write == predicted.write, "write \(path)")
            }
            // And a few spelled out.
            #expect(actual[root.workspace + "/build/out.o"]?.write == false)
            #expect(actual[root.workspace + "/build/cache/c.bin"]?.write == true)
            #expect(actual[root.workspace + "/build/cache/x.key"]?.read == false)
            #expect(actual[root.writable + "/locked/l.txt"]?.write == false)
            #expect(actual[root.outside + "/o.txt"]?.read == false)
        }
    }

    /// Agents save their login in the keychain, whose files the keychain code writes from
    /// inside the process: the keychain's folder must be writable for that to work.
    @Test func keychainNeedsItsFolderWritable() throws {
        try withFolders { root in
            let keychain = root.shared + "/test.keychain-db"
            func security(_ arguments: [String], sandboxed policy: SandboxPolicy? = nil) throws -> Int32 {
                let process = Process()
                if let policy {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
                    process.arguments = ["-p", SandboxProfile.make(for: policy), "/usr/bin/security"] + arguments
                } else {
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
                    process.arguments = arguments
                }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
                process.waitUntilExit()
                return process.terminationStatus
            }
            #expect(try security(["create-keychain", "-p", "test", keychain]) == 0)
            defer { _ = try? security(["delete-keychain", keychain]) }
            _ = try security(["unlock-keychain", "-p", "test", keychain])
            // The keychain comes last, after the options.
            func add(_ service: String) -> [String] { ["add-generic-password", "-a", "nems", "-s", service, "-w", "secret", keychain] }
            let without = SandboxPolicy(workspace: root.workspace, writablePaths: [], network: .open, allowedHosts: [])
            let with = SandboxPolicy(workspace: root.workspace, writablePaths: [root.shared], network: .open, allowedHosts: [])
            #expect(try security(add("nems-without"), sandboxed: without) != 0)
            #expect(try security(add("nems-with"), sandboxed: with) == 0)
            // And not because of the command: it works unsandboxed.
            #expect(try security(add("nems-plain")) == 0)
        }
    }

    // MARK: - Helpers

    /// Test folders in the home folder: temporary folders are always open in the sandbox,
    /// so they can't show what it blocks.
    struct Folders {
        let base: String
        var workspace: String { base + "/workspace" }
        var outside: String { base + "/outside" }
        var readable: String { base + "/readable" }
        var writable: String { base + "/writable" }
        var shared: String { base + "/shared" }

        func tilde(_ path: String) -> String {
            "~" + path.dropFirst(NSHomeDirectory().count)
        }
    }

    private func withFolders(_ body: (Folders) throws -> Void) throws {
        let base = NSHomeDirectory() + "/.nems-sandbox-tests/" + UUID().uuidString
        let folders = Folders(base: base)
        for folder in [folders.workspace, folders.outside, folders.readable, folders.writable, folders.shared] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        defer {
            try? FileManager.default.removeItem(atPath: base)
            // Only once empty: tests run in parallel, each in its own folder in there.
            rmdir(NSHomeDirectory() + "/.nems-sandbox-tests")
        }
        try body(folders)
    }

    /// Every path must have `read` and `write` access in the real sandbox, and the
    /// evaluator must say the same.
    private func expect(
        _ policy: SandboxPolicy,
        extraReadable: [String] = [],
        _ cases: [(path: String, read: Bool, write: Bool)],
        sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let actual = try probe(policy, paths: cases.map(\.path), extraReadable: extraReadable)
        for item in cases {
            let result = actual[item.path]
            #expect(result?.read == item.read, "sandbox read \(item.path)", sourceLocation: sourceLocation)
            #expect(result?.write == item.write, "sandbox write \(item.path)", sourceLocation: sourceLocation)
            let predicted = SandboxProfile.access(to: item.path, under: policy, extraReadable: extraReadable)
            #expect(predicted.read == item.read, "evaluator read \(item.path)", sourceLocation: sourceLocation)
            #expect(predicted.write == item.write, "evaluator write \(item.path)", sourceLocation: sourceLocation)
        }
    }

    /// Creates each file (outside the sandbox), then tries to read and write it inside.
    private func probe(_ policy: SandboxPolicy, paths: [String], extraReadable: [String] = []) throws -> [String: (read: Bool, write: Bool)] {
        for path in paths {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try Data("content\n".utf8).write(to: URL(fileURLWithPath: path))
        }
        let script = paths.enumerated().map { index, path in
            """
            if /bin/cat '\(path)' >/dev/null 2>&1; then echo "R\(index)=1"; else echo "R\(index)=0"; fi
            if (echo more >> '\(path)') 2>/dev/null; then echo "W\(index)=1"; else echo "W\(index)=0"; fi
            """
        }.joined(separator: "\n")
        let output = try run(policy, script: script, extraReadable: extraReadable)
        var results: [String: (read: Bool, write: Bool)] = [:]
        for (index, path) in paths.enumerated() {
            results[path] = (output.contains("R\(index)=1"), output.contains("W\(index)=1"))
        }
        return results
    }

    private func run(_ policy: SandboxPolicy, script: String, extraReadable: [String] = []) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", SandboxProfile.make(for: policy, extraReadable: extraReadable), "/bin/sh", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
