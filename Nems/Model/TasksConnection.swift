import AppKit
import NemsProtocol

/// Task calls to the server, kept off the main thread: requests are encoded on a queue
/// of their own (in the order they're made, so two quick changes land in order), and
/// answers, decoded on the connection's queue, resume their callers from there.
nonisolated final class TasksConnection: @unchecked Sendable {
    static let shared = TasksConnection()

    private let lock = NSLock()
    /// Guarded by `lock`.
    private var waiters: [UUID: CheckedContinuation<TasksReply, Error>] = [:]
    private let queue = DispatchQueue(label: "dev.nems.tasks.send", qos: .userInitiated)

    func call(_ operation: TasksOperation) async throws -> TasksReply {
        let request = TasksRequest(operation: operation)
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { waiters[request.id] = continuation }
            queue.async { ServerClient.shared.send(.tasks(request)) }
            queue.asyncAfter(deadline: .now() + 90) { [self] in
                finish(request.id, with: .failure(TaskError(.storage, "Nems' server didn't answer. If it's from an older build, restart it with Nems › Quit + Server.")))
            }
        }
    }

    /// An answer, on the connection's queue.
    func received(_ response: TasksResponse) {
        finish(response.requestID, with: response.result)
    }

    /// The server connected again: calls from before will never be answered.
    func failAll() {
        let all = lock.withLock {
            let all = waiters
            waiters.removeAll()
            return all
        }
        for waiter in all.values { waiter.resume(throwing: TaskError(.storage, "Nems' server restarted. Try again.")) }
    }

    private func finish(_ id: UUID, with result: Result<TasksReply, TaskError>) {
        guard let waiter = lock.withLock({ waiters.removeValue(forKey: id) }) else { return }
        switch result {
        case .success(let reply): waiter.resume(returning: reply)
        case .failure(let error): waiter.resume(throwing: error)
        }
    }
}

/// Work for the task views that mustn't hold up the main thread.
nonisolated enum TasksBackground {
    /// Whether two values differ (a project's thousands of tasks), compared off the main thread.
    @concurrent static func differs<Value: Equatable & Sendable>(_ old: Value?, _ new: Value) async -> Bool {
        old != new
    }

    /// Tasks by id, for lookups without scanning.
    @concurrent static func index(_ tasks: [TaskSummary]) async -> [String: TaskSummary] {
        Dictionary(tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// An attachment's copy under its own name (made once), off the main thread.
    @concurrent static func namedCopy(_ attachment: TaskAttachment) async -> URL? {
        TasksModel.namedCopy(of: attachment)
    }

    /// A file's bytes, read off the main thread.
    @concurrent static func read(_ url: URL) async -> Data? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try? Data(contentsOf: url)
    }
}

/// Attachment images, decoded off the main thread and kept, so a description or a
/// thumbnail draws from memory.
nonisolated enum TaskImages {
    nonisolated(unsafe) private static let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.totalCostLimit = 200 * 1024 * 1024
        return cache
    }()

    static func cached(_ url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    /// Reads and decodes the images not in memory yet.
    @concurrent static func preload(_ urls: [URL]) async {
        for url in urls where cached(url) == nil {
            guard let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { continue }
            // Decode now, not at the first draw.
            _ = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
            cache.setObject(image, forKey: url as NSURL, cost: data.count)
        }
    }

    /// From memory, or read now (only when it wasn't preloaded).
    static func image(_ url: URL) -> NSImage? {
        if let image = cached(url) { return image }
        guard let data = try? Data(contentsOf: url), let image = NSImage(data: data) else { return nil }
        cache.setObject(image, forKey: url as NSURL, cost: data.count)
        return image
    }
}
