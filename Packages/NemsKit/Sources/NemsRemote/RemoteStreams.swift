import Foundation

/// What a `RemotePacket.stream` carries, either way (`RemoteFeature.webTunnel`).
///
/// The phone's browser connects to sites through the Mac: the phone opens a stream with
/// `RemoteRequest.openStream`, the Mac connects to the host itself, and the bytes go back
/// and forth as `.data`. Nothing is lost or skipped: each side sends at most
/// `RemoteStreamFlow.window` bytes ahead of what the other said it passed on (`.credit`),
/// so a slow page or a slow network holds the stream rather than the whole connection.
public enum RemoteStreamFrame: Sendable, Equatable {
    /// At most `RemoteStreamFlow.chunk` bytes.
    case data(Data)
    /// All the bytes of this stream passed on so far, by the side sending this.
    case credit(Int)
    /// The stream ended, from either side; a reason when it failed.
    case close(String?)

    static let dataTag: UInt8 = 0
    static let creditTag: UInt8 = 1
    static let closeTag: UInt8 = 2
}

/// The flow control of one stream, the same on both sides: the bytes sent and the other
/// side's credit for them, and the bytes received and passed on (and the credit to give).
public struct RemoteStreamFlow: Sendable, Equatable {
    /// How far ahead a side may send: enough to keep a fast network busy.
    public static let window = 256 * 1024
    /// The most one data frame carries.
    public static let chunk = 64 * 1024
    /// Credit goes back once this much more has been passed on.
    public static let creditEvery = 64 * 1024

    public private(set) var sent = 0
    public private(set) var acknowledged = 0
    public private(set) var received = 0
    public private(set) var delivered = 0
    private var credited = 0

    public init() {}

    /// Bytes sent and not yet passed on by the other side.
    public var inFlight: Int { sent - acknowledged }
    /// Room to send more now.
    public var canSend: Bool { inFlight < Self.window }

    public mutating func didSend(_ count: Int) { sent += count }

    /// The other side's credit; never more than was sent, never going back.
    public mutating func didReceiveCredit(_ total: Int) {
        acknowledged = min(sent, max(acknowledged, total))
    }

    /// Data arrived. False when the other side sent past its window: it's broken.
    public mutating func didReceive(_ count: Int) -> Bool {
        received += count
        return received - delivered <= Self.window
    }

    /// Bytes were passed on (to the site, or to the page): the credit to send back, when
    /// it's time.
    public mutating func didDeliver(_ count: Int) -> Int? {
        delivered += count
        // Far below the window, so the other side never waits on credit that isn't due.
        guard delivered - credited >= Self.creditEvery else { return nil }
        credited = delivered
        return delivered
    }
}
