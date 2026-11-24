import Foundation
import Testing
@testable import NemsProtocol
@testable import NemsServer

@Suite(.serialized) struct HistoryIndexTests {
    private func makeIndex() throws -> (HistoryIndex, URL) {
        let url = FileManager.default.temporaryDirectory.appending(path: "nems-index-\(UUID().uuidString).sqlite")
        return (try #require(HistoryIndex(path: url)), url)
    }

    @Test func findsPartialWordsAndPaths() throws {
        let (index, url) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = UUID()
        let workspace = UUID()
        index.sessionStarted(session, directory: "/repo", at: Date())
        index.describe(session, SessionMeta(workspaceID: workspace, workspace: "api-server", tab: "fix auth", agent: "claude", isIndexed: true))
        index.append(Data("compiling src/redirect.ts\r\n\u{1b}[32mok\u{1b}[0m 12 tests passed\r\nhalf a li".utf8), session: session)
        index.addCommand("pnpm test --filter api", session: session, at: Date())
        index.flushNow()

        let hits = index.search(HistoryQuery(text: "redir"))
        #expect(hits.map(\.text) == ["compiling src/redirect.ts"])
        #expect(hits.first?.workspace == "api-server")
        #expect(hits.first?.tab == "fix auth")
        #expect(hits.first?.agent == "claude")
        #expect(hits.first?.directory == "/repo")
        // Colors are gone; several words must all match; short words work too.
        #expect(index.search(HistoryQuery(text: "tests passed")).map(\.text) == ["ok 12 tests passed"])
        #expect(index.search(HistoryQuery(text: "ok 12")).count == 1)
        // A line still being written waits for its end.
        #expect(index.search(HistoryQuery(text: "half")).isEmpty)
        // Filters.
        #expect(index.search(HistoryQuery(text: "test", commandsOnly: true)).map(\.text) == ["pnpm test --filter api"])
        #expect(index.search(HistoryQuery(text: "redir", workspaceIDs: [UUID()])).isEmpty)
        #expect(index.search(HistoryQuery(text: "redir", agent: "codex")).isEmpty)
        #expect(index.search(HistoryQuery(text: "redir", since: Date().addingTimeInterval(60))).isEmpty)
    }

    @Test func keepsRedrawnLinesOnceAndSkipsFullScreenPrograms() throws {
        let (index, url) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = UUID()
        index.append(Data("Thinking about it\r\nThinking about it\r\nThinking about it\r\n".utf8), session: session)
        index.append(Data("\u{1b}[?1049hvim screen text\r\n".utf8), session: session)
        index.flushNow()
        index.append(Data("still in vim\r\n\u{1b}[?1049lback at the shell\r\n".utf8), session: session)
        index.flushNow()
        #expect(index.search(HistoryQuery(text: "Thinking")).count == 1)
        #expect(index.search(HistoryQuery(text: "vim")).isEmpty)
        #expect(index.search(HistoryQuery(text: "shell")).map(\.text) == ["back at the shell"])

        // The prompt's echo of a command is not kept next to the command itself.
        index.addCommand("echo nems-dedupe", session: session, at: Date())
        index.append(Data("~/repo % echo nems-dedupe\r\nnems-dedupe\r\n".utf8), session: session)
        index.flushNow()
        #expect(index.search(HistoryQuery(text: "nems-dedupe")).map(\.text).sorted() == ["echo nems-dedupe", "nems-dedupe"])
    }

    @Test func leavesOutPromptsAndTypedLines() throws {
        let (index, url) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = UUID()
        index.addCommand("echo hello-world", session: session, at: Date())
        // The prompt and the typed line span two batches.
        index.append(Data("\u{1b}]133;A\u{07}swilam@mac repo % \u{1b}]133;B\u{07}echo hel".utf8), session: session)
        index.append(Data("\n".utf8), session: session)
        index.flushNow()
        index.append(Data("lo-world\r\n\u{1b}]133;C\u{07}hello-world\r\n\u{1b}]133;D;0\u{07}\u{1b}]133;A\u{07}swilam@mac repo % \r\n".utf8), session: session)
        index.flushNow()
        #expect(index.search(HistoryQuery(text: "hello-world")).map(\.text).sorted() == ["echo hello-world", "hello-world"])
        #expect(index.search(HistoryQuery(text: "swilam")).isEmpty)
    }

    @Test func replaysAroundAMatchAndForgetsExcludedWorkspaces() throws {
        let (index, url) = try makeIndex()
        defer { try? FileManager.default.removeItem(at: url) }
        let session = UUID()
        index.append(Data((1...20).map { "line number \($0)" }.joined(separator: "\n").appending("\n").utf8), session: session)
        index.flushNow()
        let hit = try #require(index.search(HistoryQuery(text: "number 10")).first)
        let lines = index.context(session: session, around: hit.id, before: 2, after: 2)
        #expect(lines.map(\.text) == ["line number 8", "line number 9", "line number 10", "line number 11", "line number 12"])

        index.describe(session, SessionMeta(workspaceID: nil, workspace: "secret", tab: "x", agent: nil, isIndexed: false))
        index.append(Data("never kept\n".utf8), session: session)
        index.flushNow()
        #expect(index.search(HistoryQuery(text: "line")).isEmpty)
        #expect(index.search(HistoryQuery(text: "kept")).isEmpty)
    }
}
