import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite struct SandboxTests {
    @Test func allowlistMatchesHostsAndSubdomains() {
        let hosts = ["npmjs.org", "*.anthropic.com", ".github.com"]
        #expect(SandboxPolicy.allows("registry.npmjs.org", in: hosts))
        #expect(SandboxPolicy.allows("npmjs.org", in: hosts))
        #expect(SandboxPolicy.allows("api.anthropic.com", in: hosts))
        #expect(SandboxPolicy.allows("github.com", in: hosts))
        #expect(!SandboxPolicy.allows("evilnpmjs.org", in: hosts))
        #expect(!SandboxPolicy.allows("example.com", in: hosts))
        #expect(!SandboxPolicy.allows("example.com", in: []))
    }

    @Test func findsPathsInPermissionErrors() {
        let output = """
        zsh:1: operation not permitted: /Users/me/.config/gh/hosts.yml
        mkdir: /opt/tool: Operation not permitted
        Error: EPERM: operation not permitted, open '/Users/me/.npmrc'
        PermissionError: [Errno 1] Operation not permitted: '/etc/hosts'
        \u{1b}[31merror: could not lock config file /Users/me/.gitconfig: Operation not permitted\u{1b}[0m
        """
        let paths = Set(SandboxProfile.blockedPaths(in: output))
        #expect(paths.contains("/Users/me/.config/gh/hosts.yml"))
        #expect(paths.contains("/opt/tool"))
        #expect(paths.contains("/Users/me/.npmrc"))
        #expect(paths.contains("/etc/hosts"))
        #expect(paths.contains("/Users/me/.gitconfig"))
    }

    @Test func resolvesRelativePathsInPermissionErrors() {
        let paths = SandboxProfile.blockedPaths(in: "zsh: operation not permitted: ../parent.txt\nmkdir: build/out: Operation not permitted", relativeTo: "/Users/me/project")
        #expect(paths.contains("/Users/me/parent.txt"))
        #expect(paths.contains("/Users/me/project/build/out"))
    }

    @Test func ignoresTerminalEscapesAroundPaths() {
        let output = "zsh: operation not permitted: ../parent.txt\r\n\u{1b}]133;C\u{07}\u{1b}]2;zsh\u{07}\u{1b}[1m%\u{1b}[0m"
        let paths = SandboxProfile.blockedPaths(in: output, relativeTo: "/Users/me/project")
        #expect(paths == ["/Users/me/parent.txt"])
    }

    @Test func profileLimitsWritesAndNetwork() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "nems-sandbox-\(UUID().uuidString)")
        let workspace = root.appending(path: "workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = NSHomeDirectory() + "/.nems-sandbox-test-\(UUID().uuidString)"
        let policy = SandboxPolicy(workspace: workspace.path, writablePaths: [], network: .off, allowedHosts: [])
        let script = """
        echo hi > '\(workspace.path)/inside.txt' && echo inside-ok
        echo hi > '\(outside)' 2>/dev/null || echo outside-blocked
        /usr/bin/curl -s -m 3 -o /dev/null https://example.com && echo net-open || echo net-blocked
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-p", SandboxProfile.make(for: policy), "/bin/sh", "-c", script]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        try? FileManager.default.removeItem(atPath: outside)
        #expect(output.contains("inside-ok"))
        #expect(output.contains("outside-blocked"))
        #expect(output.contains("net-blocked"))
    }

    @Test func proxyRefusesHostsNotAllowed() async throws {
        let blocked = Blocked()
        let proxy = try #require(SandboxProxy(hosts: ["example.org"]) { host in blocked.add(host) })
        defer { proxy.stop() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        process.arguments = ["-s", "-o", "/dev/null", "-w", "%{http_code}", "-x", "http://127.0.0.1:\(proxy.port)", "http://not-allowed.invalid/"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let code = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(code == "403")
        #expect(blocked.hosts == ["not-allowed.invalid"])
    }

    private final class Blocked: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [String] = []
        func add(_ host: String) { lock.withLock { list.append(host) } }
        var hosts: [String] { lock.withLock { list } }
    }
}
