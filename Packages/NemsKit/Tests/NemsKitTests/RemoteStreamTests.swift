import Foundation
import Network
import Testing
@testable import NemsProtocol
@testable import NemsRemote
@testable import NemsServer

/// The phone's browser connecting through the Mac (`RemoteFeature.webTunnel`).
@Suite(.serialized) struct RemoteStreamTests {
    let host = RemoteHostTests()

    @Test func streamFramesRoundTrip() throws {
        let frames: [RemoteStreamFrame] = [.data(Data([1, 2, 3])), .data(Data()), .credit(70_000), .close(nil), .close("No route")]
        for frame in frames {
            let packet = RemotePacket.stream(id: 0xDEAD_BEEF, frame)
            #expect(try RemotePacket(decoding: packet.encoded) == packet)
        }
        #expect(throws: RemoteWireError.self) { try RemotePacket(decoding: Data([3, 0, 0, 0, 1, 9])) }
        #expect(throws: RemoteWireError.self) { try RemotePacket(decoding: Data([3, 0, 0, 0, 1, 1, 0])) }
    }

    @Test func flowKeepsToTheWindow() {
        var flow = RemoteStreamFlow()
        flow.didSend(RemoteStreamFlow.window)
        #expect(!flow.canSend)
        flow.didReceiveCredit(RemoteStreamFlow.window * 2)
        #expect(flow.acknowledged == RemoteStreamFlow.window)
        #expect(flow.canSend)

        var receiver = RemoteStreamFlow()
        let fits = receiver.didReceive(RemoteStreamFlow.window)
        let early = receiver.didDeliver(1000)
        let due = receiver.didDeliver(RemoteStreamFlow.creditEvery)
        let tooMuch = receiver.didReceive(RemoteStreamFlow.window)
        #expect(fits)
        #expect(early == nil)
        #expect(due == 1000 + RemoteStreamFlow.creditEvery)
        #expect(!tooMuch)
    }

    /// A site on this Mac: echoes what it gets, or sends `payload` and hangs up.
    final class Site: @unchecked Sendable {
        let listener: NWListener
        let queue = DispatchQueue(label: "test.site")
        var connections: [NWConnection] = []

        init(payload: Data? = nil) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                if let payload {
                    connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                } else {
                    Self.echo(connection)
                }
            }
            listener.start(queue: queue)
        }

        static func echo(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                if let data, !data.isEmpty { connection.send(content: data, completion: .idempotent) }
                if !complete, error == nil { echo(connection) }
            }
        }

        var port: UInt16? { listener.port?.rawValue }
        func stop() { listener.cancel(); connections.forEach { $0.cancel() } }
    }

    private func pairedPhone(_ invitation: PairingInvitation, port: UInt16, accepts: [String]? = RemoteClientInfo.acceptedByThisBuild) throws -> RemoteHostTests.FakePhone {
        let info = RemoteClientInfo(deviceID: UUID(), name: "Test iPhone", kind: "iPhone", appVersion: "1.0", accepts: accepts)
        let phone = RemoteHostTests.FakePhone(identity: RemoteIdentity(), info: info, mac: .pairing(invitation), port: port)
        try #require(host.waitUntil { phone.all.contains { if case .welcome = $0 { true } else { false } } })
        return phone
    }

    @Test func aStreamCarriesBytesBothWays() throws {
        try host.withHost { _, inbox, _, invitation in
            let site = try Site()
            defer { site.stop() }
            try #require(host.waitUntil { site.port != nil })
            let phone = try pairedPhone(invitation, port: try #require(inbox.status?.port))
            defer { phone.close() }

            let open = phone.send(.openStream(id: 1, host: "localhost", port: site.port!))
            #expect(host.waitUntil { phone.response(to: open) == .ok })
            phone.send(.data(Data("GET / HTTP/1.1\r\n\r\n".utf8)), on: 1)
            #expect(host.waitUntil { phone.streamData(1) == Data("GET / HTTP/1.1\r\n\r\n".utf8) })

            // Closed by the phone: data for it afterwards is answered with a close.
            phone.send(.close(nil), on: 1)
            usleep(100_000)
            phone.send(.data(Data("late".utf8)), on: 1)
            #expect(host.waitUntil { phone.streamClosed(1) })

            // Nothing listening: said plainly.
            let refused = phone.send(.openStream(id: 2, host: "127.0.0.1", port: 9))
            #expect(host.waitUntil { if case .failure(let text)? = phone.response(to: refused) { text.contains("Nothing is listening") } else { false } })
            let junk = phone.send(.openStream(id: 3, host: "evil host/../", port: 80))
            #expect(host.waitUntil { if case .failure? = phone.response(to: junk) { true } else { false } })
            #expect(inbox.status?.devices.isEmpty == false)
        }
    }

    @Test func aSlowPhoneHoldsTheSiteWithoutLosingBytes() throws {
        let payload = Data((0..<(1_500_000)).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try host.withHost { _, inbox, _, invitation in
            let site = try Site(payload: payload)
            defer { site.stop() }
            try #require(host.waitUntil { site.port != nil })
            let phone = try pairedPhone(invitation, port: try #require(inbox.status?.port))
            defer { phone.close() }

            let open = phone.send(.openStream(id: 7, host: "127.0.0.1", port: site.port!))
            #expect(host.waitUntil { phone.response(to: open) == .ok })
            // No credit yet: the Mac stops at its window.
            #expect(host.waitUntil { phone.streamData(7).count >= RemoteStreamFlow.window })
            usleep(300_000)
            #expect(phone.streamData(7).count < RemoteStreamFlow.window + RemoteStreamFlow.chunk)
            #expect(!phone.streamClosed(7))

            // Taking it all, a window at a time.
            #expect(host.waitUntil(timeout: 15) {
                let got = phone.streamData(7).count
                phone.send(.credit(got), on: 7)
                usleep(20_000)
                return got == payload.count
            })
            #expect(phone.streamData(7) == payload)
            #expect(host.waitUntil { phone.streamClosed(7) })
        }
    }

    @Test func onlyFullAccessAndNewPhonesGetStreams() throws {
        try host.withHost { _, inbox, app, invitation in
            let port = try #require(inbox.status?.port)
            let site = try Site()
            defer { site.stop() }
            try #require(host.waitUntil { site.port != nil })

            // A phone that doesn't read stream packets is never sent one.
            let old = try pairedPhone(invitation, port: port, accepts: [RemoteClientInfo.compressedTerminal, RemoteClientInfo.terminalFlow])
            defer { old.close() }
            let asked = old.send(.openStream(id: 1, host: "127.0.0.1", port: site.port!))
            #expect(host.waitUntil { if case .unsupported? = old.response(to: asked) { true } else { false } })

            // Read only: refused, and open streams end when access is lowered.
            try host.sendRemote(.startPairing(macName: "Test Mac"), on: app)
            try #require(host.waitUntil { inbox.invitation?.secret != invitation.secret })
            let phone = try pairedPhone(try #require(inbox.invitation), port: port)
            defer { phone.close() }
            let open = phone.send(.openStream(id: 1, host: "127.0.0.1", port: site.port!))
            #expect(host.waitUntil { phone.response(to: open) == .ok })
            try host.sendRemote(.setAccess(deviceID: phone.deviceID, .readOnly), on: app)
            #expect(host.waitUntil { phone.all.contains { $0 == .accessChanged(.readOnly) } })
            phone.send(.data(Data("after".utf8)), on: 1)
            usleep(300_000)
            #expect(phone.streamData(1).isEmpty)
            let denied = phone.send(.openStream(id: 2, host: "127.0.0.1", port: site.port!))
            #expect(host.waitUntil { if case .denied? = phone.response(to: denied) { true } else { false } })
        }
    }
}

@Suite struct CertificateTrustTests {
    @Test func notACertificateIsRefused() {
        #expect(RemoteHost.certificateProblem(host: "saasykit.test", chain: [Data("nope".utf8)]) != nil)
        #expect(RemoteHost.certificateProblem(host: "saasykit.test", chain: []) != nil)
        #expect(RemoteHost.certificateProblem(host: "bad host/x", chain: [Data([1])]) != nil)
    }

    @Test func checkCertificateNeedsFullAccessAndTheServer() {
        let request = RemoteRequest.checkCertificate(host: "a.test", chain: [])
        #expect(request.needsFullAccess)
        #expect(!request.isForApp)
    }
}
