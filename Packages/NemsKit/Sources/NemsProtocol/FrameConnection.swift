import Foundation
import Darwin

/// A framed, non-blocking, bidirectional connection over a socket fd.
///
/// All state is confined to `queue`. `send` may be called from any thread; callbacks
/// run on `queue`.
public final class FrameConnection: @unchecked Sendable {
    public let queue: DispatchQueue
    private let fd: Int32
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var writeSourceResumed = false
    private var pending = Data()
    private var decoder = FrameDecoder()
    private var isClosed = false
    /// The other side stopped reading (it hung up): nothing more is written, but what it
    /// sent before hanging up is still read, up to its end.
    private var cannotWrite = false

    /// Called for every complete frame received.
    public var onFrame: (@Sendable (Frame) -> Void)?
    /// Called once when the connection closes, from either side.
    public var onClose: (@Sendable () -> Void)?

    /// Bytes queued but not yet written; lets the server notice slow clients.
    public var pendingByteCount: Int { pending.count }

    public init(fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        self.queue = queue
        UnixSocket.setNonBlocking(fd)
        UnixSocket.setCloseOnExec(fd)
        UnixSocket.setNoSigPipe(fd)
    }

    deinit {
        releaseWriteSource()
        readSource?.cancel()
    }

    /// libdispatch traps when a suspended source is released, so it is resumed before cancelling.
    private func releaseWriteSource() {
        guard let writeSource else { return }
        if !writeSourceResumed { writeSource.resume() }
        writeSource.cancel()
        self.writeSource = nil
        writeSourceResumed = false
    }

    public func start() {
        queue.async { [self] in
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.readAvailable() }
            // The fd must outlive both sources, so it is closed once reading is cancelled.
            let fd = fd
            source.setCancelHandler { Darwin.close(fd) }
            readSource = source
            source.resume()

            let writer = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
            writer.setEventHandler { [weak self] in self?.flush() }
            writeSource = writer
        }
    }

    public func send(_ frame: Frame) {
        let bytes = frame.encoded()
        queue.async { [self] in
            guard !isClosed, !cannotWrite else { return }
            pending.append(bytes)
            flush()
        }
    }

    public func send<M: Encodable>(_ message: M) {
        send(.message(message))
    }

    public func close() {
        queue.async { [self] in closeOnQueue() }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count > 0 {
                decoder.append(Data(buffer[0..<count]))
                if count < buffer.count { break }
            } else if count == 0 {
                closeOnQueue()
                return
            } else {
                if errno == EAGAIN || errno == EINTR { break }
                closeOnQueue()
                return
            }
        }
        do {
            while let frame = try decoder.next() {
                onFrame?(frame)
                if isClosed { return }
            }
        } catch {
            closeOnQueue()
        }
    }

    private func flush() {
        while !pending.isEmpty {
            let written = pending.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if written > 0 {
                pending.removeFirst(written)
            } else if written < 0, errno == EAGAIN || errno == EINTR {
                break
            } else {
                // A client that sends and hangs up at once (`nems hook`: a hello and an
                // event) is gone before the hello's answer is written. Closing here
                // dropped the event still waiting to be read; reading on reaches it, then
                // the end, which closes.
                cannotWrite = true
                pending = Data()
                releaseWriteSource()
                return
            }
        }
        if pending.isEmpty { pending = Data() }
        // Only watch for writability while there is something left to write.
        if pending.isEmpty, writeSourceResumed {
            writeSource?.suspend()
            writeSourceResumed = false
        } else if !pending.isEmpty, !writeSourceResumed {
            writeSource?.resume()
            writeSourceResumed = true
        }
    }

    private func closeOnQueue() {
        guard !isClosed else { return }
        isClosed = true
        releaseWriteSource()
        if let readSource {
            readSource.cancel()
        } else {
            Darwin.close(fd)
        }
        pending = Data()
        let handler = onClose
        onClose = nil
        onFrame = nil
        handler?()
    }
}
