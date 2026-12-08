import Foundation
import Network
import NemsRemote

/// The TCP connections one phone's browser has open through this Mac
/// (`RemoteFeature.webTunnel`). Used on the server's queue only.
///
/// Each is a real connection from the Mac to the host the phone asked for, so `localhost`
/// and whatever this Mac's network reaches work on the phone. Bytes are passed on as they
/// come, at most `RemoteStreamFlow.window` ahead of what the phone has taken, each way.
final class RemoteStreamTable: @unchecked Sendable {
    /// Open at once, per phone: a page with many images opens a few dozen.
    static let maximumOpen = 64
    /// Still connecting, per phone.
    static let maximumConnecting = 16
    static let connectTimeout: TimeInterval = 10

    private final class Stream: @unchecked Sendable {
        let connection: NWConnection
        var flow = RemoteStreamFlow()
        var isReady = false
        var isReading = false
        /// Answers `openStream` once connected or failed.
        var opened: (@Sendable (String?) -> Void)?

        init(connection: NWConnection, opened: @escaping @Sendable (String?) -> Void) {
            self.connection = connection
            self.opened = opened
        }
    }

    private let queue: DispatchQueue
    /// A frame for the phone.
    private let send: @Sendable (UInt32, RemoteStreamFrame) -> Void
    private var streams: [UInt32: Stream] = [:]
    /// Every host:port asked for, for the activity log.
    private(set) var hosts: Set<String> = []

    init(queue: DispatchQueue, send: @escaping @Sendable (UInt32, RemoteStreamFrame) -> Void) {
        self.queue = queue
        self.send = send
    }

    var count: Int { streams.count }

    /// Connects; `opened` gets nil once connected, or why not.
    func open(id: UInt32, host rawHost: String, port: UInt16, opened: @escaping @Sendable (String?) -> Void) {
        let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard Self.isValid(host), port > 0 else {
            opened("That isn't an address.")
            return
        }
        guard streams[id] == nil else {
            opened("That stream is open already.")
            return
        }
        guard streams.count < Self.maximumOpen,
              streams.values.filter({ !$0.isReady }).count < Self.maximumConnecting else {
            opened("Too many connections at once.")
            return
        }
        // "0.0.0.0" in a dev server's printout means this Mac.
        let target = host == "0.0.0.0" ? "127.0.0.1" : host
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = Int(Self.connectTimeout)
        tcp.noDelay = true
        let connection = NWConnection(host: NWEndpoint.Host(target), port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: nil, tcp: tcp))
        let stream = Stream(connection: connection, opened: opened)
        streams[id] = stream
        hosts.insert("\(host):\(port)")
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.streams[id] === stream else { return }
            switch state {
            case .ready:
                stream.isReady = true
                stream.opened?(nil)
                stream.opened = nil
                self.read(id, stream)
            case .waiting(let error), .failed(let error):
                self.end(id, reason: Self.describe(error, host: host, port: port), tellPhone: stream.opened == nil)
            case .cancelled:
                self.end(id, reason: nil, tellPhone: stream.opened == nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.connectTimeout + 1) { [weak self] in
            guard let self, self.streams[id] === stream, !stream.isReady else { return }
            self.end(id, reason: "\(host):\(port) didn't answer.", tellPhone: false)
        }
    }

    /// A frame from the phone.
    func received(_ frame: RemoteStreamFrame, for id: UInt32) {
        guard let stream = streams[id] else {
            // Closed here meanwhile: say so, unless it's the phone's own close crossing ours.
            if case .close = frame { return }
            send(id, .close(nil))
            return
        }
        switch frame {
        case .data(let bytes):
            guard stream.isReady, stream.flow.didReceive(bytes.count) else {
                end(id, reason: "Sent too much at once.", tellPhone: true)
                return
            }
            stream.connection.send(content: bytes, completion: .contentProcessed { [weak self] error in
                guard let self, self.streams[id] === stream else { return }
                if error != nil {
                    self.end(id, reason: nil, tellPhone: true)
                } else if let credit = stream.flow.didDeliver(bytes.count) {
                    self.send(id, .credit(credit))
                }
            })
        case .credit(let total):
            stream.flow.didReceiveCredit(total)
            read(id, stream)
        case .close:
            end(id, reason: nil, tellPhone: false)
        }
    }

    /// Everything, when the phone goes or may no longer do this.
    func closeAll() {
        for (id, stream) in streams {
            stream.opened?("Closed.")
            stream.opened = nil
            stream.connection.stateUpdateHandler = nil
            stream.connection.cancel()
            streams[id] = nil
        }
    }

    private func read(_ id: UInt32, _ stream: Stream) {
        guard stream.isReady, !stream.isReading, stream.flow.canSend else { return }
        stream.isReading = true
        stream.connection.receive(minimumIncompleteLength: 1, maximumLength: RemoteStreamFlow.chunk) { [weak self] data, _, isComplete, error in
            guard let self, self.streams[id] === stream else { return }
            stream.isReading = false
            if let data, !data.isEmpty {
                stream.flow.didSend(data.count)
                self.send(id, .data(data))
            }
            if isComplete || error != nil {
                self.end(id, reason: nil, tellPhone: true)
            } else {
                self.read(id, stream)
            }
        }
    }

    private func end(_ id: UInt32, reason: String?, tellPhone: Bool) {
        guard let stream = streams.removeValue(forKey: id) else { return }
        stream.connection.stateUpdateHandler = nil
        stream.connection.cancel()
        if let opened = stream.opened {
            opened(reason ?? "Couldn't connect.")
        } else if tellPhone {
            send(id, .close(reason))
        }
    }

    /// A host name or address: no spaces, slashes or other things a URL would carry.
    static func isValid(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 253 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_:%"))
        return host.unicodeScalars.allSatisfy { allowed.contains($0) && $0.isASCII }
    }

    private static func describe(_ error: NWError, host: String, port: UInt16) -> String {
        if case .posix(let code) = error, code == .ECONNREFUSED {
            return "Nothing is listening on \(host):\(port) on your computer."
        }
        if case .dns = error { return "Your computer can't find \(host)." }
        return "Couldn't connect to \(host):\(port) from your computer."
    }
}

extension RemoteHost {
    /// Nil when this Mac trusts `chain` (DER, leaf first) for a TLS connection to `host`,
    /// as Safari on it would; otherwise why not.
    static func certificateProblem(host: String, chain: [Data]) -> String? {
        guard !chain.isEmpty, chain.count <= 10, RemoteStreamTable.isValid(host) else { return "That isn't a certificate." }
        let certificates = chain.compactMap { SecCertificateCreateWithData(nil, $0 as CFData) }
        guard certificates.count == chain.count else { return "That isn't a certificate." }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateSSL(true, host as CFString), &trust) == errSecSuccess,
              let trust else { return "Couldn't check the certificate." }
        var error: CFError?
        guard SecTrustEvaluateWithError(trust, &error) else {
            // Trusted, but for another name: a local site that isn't set up for HTTPS gets
            // the server's default certificate (Herd and Valet do this).
            SecTrustSetPolicies(trust, SecPolicyCreateBasicX509())
            if SecTrustEvaluateWithError(trust, nil) {
                return "\(host) sent a certificate for another site. Open http://\(host) instead, or set it up for HTTPS on your computer (for Herd: herd secure)."
            }
            return "Your computer doesn't trust the certificate of \(host) either."
        }
        return nil
    }
}
