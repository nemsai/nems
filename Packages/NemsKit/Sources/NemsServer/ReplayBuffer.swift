import Foundation

/// Keeps the most recent output of a session so a reattaching client can rebuild the screen.
///
/// When the buffer overflows it drops the oldest bytes, cutting at a line break where
/// possible so the replay does not start in the middle of an escape sequence.
///
/// What the dropped bytes switched on is kept, though: a full-screen program (Claude Code,
/// vim) turns on the alternate screen and mouse reporting once, at launch, and redraws
/// megabytes after that. Without those modes a client attaching later would show the
/// redraws as scrollback, and a swipe would scroll that instead of the program.
struct ReplayBuffer {
    let capacity: Int
    private(set) var bytes = Data()
    /// The DEC private modes the dropped bytes left set or reset, by number.
    private var droppedModes: [Int: Bool] = [:]
    /// Whether the program has switched to the alternate screen (full-screen TUIs).
    private(set) var isAlternateScreen = false

    init(capacity: Int) {
        self.capacity = capacity
    }

    private static let enterAlternate: [[UInt8]] = ["\u{1b}[?1049h", "\u{1b}[?1047h", "\u{1b}[?47h"].map { Array($0.utf8) }
    private static let leaveAlternate: [[UInt8]] = ["\u{1b}[?1049l", "\u{1b}[?1047l", "\u{1b}[?47l"].map { Array($0.utf8) }

    /// What to send a client attaching now: the modes the dropped output left behind, then
    /// the output kept.
    var screen: Data {
        Self.preamble(droppedModes) + bytes
    }

    /// Like `screen`, but at most about `limit` bytes of output, for a phone: a full-screen
    /// agent redraws all the time, so the end rebuilds its screen, and the start would
    /// only cost seconds on a slow network. It starts at a frame (a synchronized update)
    /// near the cut when there is one, else at a line, with the modes of everything
    /// left out.
    func screen(limit: Int) -> Data {
        guard bytes.count > limit else { return screen }
        let array = [UInt8](bytes)
        var cut = array.count - limit
        if let frame = Self.firstIndex(of: Self.frameStart, in: array, from: cut, before: min(array.count, cut + 64 * 1024)) {
            cut = frame
        } else if let newline = array[cut..<min(array.count, cut + 4096)].firstIndex(of: 0x0A) {
            cut = newline + 1
        }
        var modes = droppedModes
        Self.applyModes(in: Array(array[..<cut]), to: &modes)
        return Self.preamble(modes) + Data(array[cut...])
    }

    /// Where a synchronized update, one whole redraw of a full-screen program, begins.
    private static let frameStart = Array("\u{1b}[?2026h".utf8)

    private static func firstIndex(of sequence: [UInt8], in array: [UInt8], from start: Int, before end: Int) -> Int? {
        var index = start
        while index < end {
            if array[index] == 0x1B, matches(array, at: index, sequence) { return index }
            index += 1
        }
        return nil
    }

    /// The escape sequences that set `modes` again.
    private static func preamble(_ modes: [Int: Bool]) -> Data {
        var preamble = Data()
        for (mode, isSet) in modes.sorted(by: { $0.key < $1.key }) {
            preamble.append(contentsOf: Array("\u{1b}[?\(mode)\(isSet ? "h" : "l")".utf8))
        }
        return preamble
    }

    /// The last `count` bytes (all of them when there are fewer).
    func tail(_ count: Int) -> Data {
        bytes.count <= count ? bytes : Data(bytes.suffix(count))
    }

    mutating func append(_ chunk: Data) {
        trackAlternateScreen(in: chunk)
        bytes.append(chunk)
        guard bytes.count > capacity else { return }

        // Trim to three quarters so trimming does not happen on every chunk.
        var cut = bytes.count - capacity * 3 / 4
        let searchEnd = min(bytes.count, cut + 4096)
        if let newline = bytes[(bytes.startIndex + cut)..<(bytes.startIndex + searchEnd)].firstIndex(of: 0x0A) {
            cut = newline - bytes.startIndex + 1
        }
        Self.applyModes(in: [UInt8](bytes.prefix(cut)), to: &droppedModes)
        bytes = Data(bytes.dropFirst(cut))
    }

    /// The modes worth carrying over: how the screen, cursor keys, mouse and paste behave.
    /// Ones that could leave a client stuck (synchronized output) are left out.
    static let carriedModes: Set<Int> = [
        1, // application cursor keys
        25, // cursor shown
        47, 1047, 1049, // alternate screen
        1000, 1002, 1003, // mouse reporting: clicks, drags, all motion
        1004, // focus events
        1005, 1006, 1015, // mouse encodings
        1007, // wheel as arrow keys on the alternate screen
        2004, // bracketed paste
    ]

    /// Applies every `ESC [ ? n ; … h|l` in `array` to `modes`; a full reset (`ESC c`)
    /// clears them.
    static func applyModes(in array: [UInt8], to modes: inout [Int: Bool]) {
        var index = 0
        while index < array.count {
            guard array[index] == 0x1B, index + 1 < array.count else { index += 1; continue }
            if array[index + 1] == 0x63 { // "c"
                modes.removeAll()
                index += 2
                continue
            }
            guard array[index + 1] == 0x5B, index + 2 < array.count, array[index + 2] == 0x3F else { index += 1; continue }
            var cursor = index + 3
            var numbers: [Int] = []
            var current: Int?
            var final: UInt8?
            while cursor < array.count, cursor - index < 64 {
                let byte = array[cursor]
                if (0x30...0x39).contains(byte) {
                    current = (current ?? 0) * 10 + Int(byte - 0x30)
                } else if byte == 0x3B {
                    if let value = current { numbers.append(value) }
                    current = nil
                } else {
                    final = byte
                    break
                }
                cursor += 1
            }
            if let value = current { numbers.append(value) }
            if final == 0x68 || final == 0x6C { // "h" set, "l" reset
                for mode in numbers where carriedModes.contains(mode) {
                    modes[mode] = final == 0x68
                }
            }
            index = cursor + 1
        }
    }

    /// Scans for the last alternate-screen toggle in the chunk. Sequences split across
    /// chunks are missed, which only costs a skipped redraw nudge.
    private mutating func trackAlternateScreen(in chunk: Data) {
        guard chunk.contains(0x1B) else { return }
        let array = [UInt8](chunk)
        var lastEnter = -1
        var lastLeave = -1
        for index in array.indices where array[index] == 0x1B {
            for sequence in Self.enterAlternate where Self.matches(array, at: index, sequence) {
                lastEnter = index
            }
            for sequence in Self.leaveAlternate where Self.matches(array, at: index, sequence) {
                lastLeave = index
            }
        }
        if lastEnter > lastLeave { isAlternateScreen = true }
        if lastLeave > lastEnter { isAlternateScreen = false }
    }

    private static func matches(_ array: [UInt8], at index: Int, _ sequence: [UInt8]) -> Bool {
        guard index + sequence.count <= array.count else { return false }
        return array[index..<(index + sequence.count)].elementsEqual(sequence)
    }
}
