import Foundation
import Network

/// A byte stream to one phone or iPad. `RemoteHost` runs the handshake and the encrypted
/// records over it without knowing how the bytes travel: a TCP connection on the local
/// network (`NetworkRemoteTransport`), or, later, a session through the relay.
///
/// The relay only forwards the records, so a relay session is just another transport:
/// open it when the relay says a device is waiting and hand it to `RemoteHost.accept`.
protocol RemoteTransport: AnyObject, Sendable {
    /// Starts the stream. `handler` runs on `queue`: `.received` for each chunk as it
    /// arrives, then `.closed` exactly once, whichever side ended it.
    func start(queue: DispatchQueue, handler: @escaping @Sendable (RemoteTransportEvent) -> Void)
    /// Queues bytes in order. `sent` runs on the start queue once they've left (or the
    /// stream ended first), for a last word before closing.
    func send(_ bytes: Data, sent: (@Sendable () -> Void)?)
    /// Ends the stream; `.closed` follows if it hadn't come yet.
    func close()
}

extension RemoteTransport {
    func send(_ bytes: Data) {
        send(bytes, sent: nil)
    }
}

enum RemoteTransportEvent: Sendable {
    case received(Data)
    case closed
}

/// A phone on the local network: one accepted TCP connection.
final class NetworkRemoteTransport: RemoteTransport, @unchecked Sendable {
    private let connection: NWConnection
    private var handler: (@Sendable (RemoteTransportEvent) -> Void)?
    /// Set once `.closed` went out; used on the start queue only.
    private var isClosed = false

    init(_ connection: NWConnection) {
        self.connection = connection
    }

    func start(queue: DispatchQueue, handler: @escaping @Sendable (RemoteTransportEvent) -> Void) {
        self.handler = handler
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.finish()
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }

    func send(_ bytes: Data, sent: (@Sendable () -> Void)?) {
        guard let sent else {
            connection.send(content: bytes, completion: .idempotent)
            return
        }
        connection.send(content: bytes, completion: .contentProcessed { _ in sent() })
    }

    func close() {
        connection.cancel()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty { self.handler?(.received(data)) }
            if isComplete || error != nil {
                self.connection.cancel()
                self.finish()
            } else {
                self.receive()
            }
        }
    }

    private func finish() {
        guard !isClosed else { return }
        isClosed = true
        let handler = handler
        self.handler = nil
        handler?(.closed)
    }
}
