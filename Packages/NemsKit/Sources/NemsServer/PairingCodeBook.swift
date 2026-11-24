import Foundation
import NemsPairing
import NemsRemote

/// The six digits the Mac shows, and how often they may be guessed. In memory only.
///
/// A code lasts five minutes and renews only while Settings shows it. It pairs one device.
/// Five wrong guesses replace it; ten pause typed codes until "New code" on the Mac; there
/// are never more than thirty guesses an hour. QR codes aren't affected.
struct PairingCodeBook {
    static let lifetime: TimeInterval = 5 * 60
    /// A try that began before the code ran out may still finish.
    static let grace: TimeInterval = 20
    static let wrongPerCode = 5
    static let wrongBeforePause = 10
    static let guessesPerHour = 30

    private struct Code {
        let id = UUID()
        let digits = PairingCodeBook.newDigits()
        let expiresAt: Date
        var guesses = 0
    }

    private var code: Code?
    /// The one that just ran out, for tries already under way.
    private var previous: Code?
    private var wrongSinceNewCode = 0
    private var guessTimes: [Date] = []
    private(set) var isPaused = false
    /// Settings shows it.
    private(set) var isShown = false

    /// Uniform: `Int.random` draws from the system's secure generator without bias.
    static func newDigits() -> String {
        String(format: "%06d", Int.random(in: 0..<1_000_000))
    }

    mutating func setShown(_ shown: Bool, now: Date = Date()) {
        isShown = shown
        refresh(now: now)
    }

    /// Runs the code out, and renews it while it's shown. True when what's shown changed.
    @discardableResult
    mutating func refresh(now: Date = Date()) -> Bool {
        let before = code?.id
        guessTimes.removeAll { now.timeIntervalSince($0) >= 3600 }
        if let current = code, current.expiresAt <= now {
            previous = current
            code = nil
        }
        if let old = previous, old.expiresAt.addingTimeInterval(Self.grace) <= now { previous = nil }
        if isShown, !isPaused, code == nil, guessTimes.count < Self.guessesPerHour {
            code = Code(expiresAt: now.addingTimeInterval(Self.lifetime))
        }
        return before != code?.id
    }

    /// "New code", on the Mac: also lifts the pause. The hourly limit stays.
    mutating func renew(now: Date = Date()) {
        isPaused = false
        wrongSinceNewCode = 0
        code = nil
        previous = nil
        refresh(now: now)
    }

    /// Access on this network went off.
    mutating func clear() {
        code = nil
        previous = nil
    }

    /// The code for a try starting now; `id` goes back into `countGuess`.
    mutating func begin(now: Date = Date()) -> Result<(id: UUID, digits: String), CodePairing.Refusal> {
        refresh(now: now)
        guard guessTimes.count < Self.guessesPerHour else { return .failure(.busy) }
        guard !isPaused, let code else { return .failure(.unavailable) }
        return .success((code.id, code.digits))
    }

    /// Before a guess is checked. Counts it as wrong until `checked` says otherwise.
    mutating func countGuess(_ id: UUID, now: Date = Date()) -> CodePairing.Refusal? {
        refresh(now: now)
        guard !isPaused else { return .unavailable }
        guard guessTimes.count < Self.guessesPerHour else { return .busy }
        if code?.id == id {
            guard code!.guesses < Self.wrongPerCode else { return .expired }
            code!.guesses += 1
        } else if previous?.id == id {
            guard previous!.guesses < Self.wrongPerCode else { return .expired }
            previous!.guesses += 1
        } else {
            return .expired
        }
        guessTimes.append(now)
        wrongSinceNewCode += 1
        return nil
    }

    mutating func checked(_ id: UUID, correct: Bool, now: Date = Date()) {
        if correct {
            // One code, one device.
            wrongSinceNewCode -= 1
            code = nil
            previous = nil
        } else if wrongSinceNewCode >= Self.wrongBeforePause {
            isPaused = true
            code = nil
            previous = nil
        } else if code?.id == id, code!.guesses >= Self.wrongPerCode {
            code = nil
            previous = nil
        }
        refresh(now: now)
    }

    func shown(now: Date = Date()) -> RemotePairingCode {
        var shown = RemotePairingCode(isPaused: isPaused)
        if guessTimes.count >= Self.guessesPerHour, let first = guessTimes.first {
            shown.blockedUntil = first.addingTimeInterval(3600)
        } else if isShown, let code, code.expiresAt > now {
            shown.digits = code.digits
            shown.expiresAt = code.expiresAt
        }
        return shown
    }
}
