#if DEBUG
import AppKit

/// Measures tab switches in a test copy of the app (NEMS_PERF_PROBE=1 and NEMS_DATA_DIR):
/// a script selects tabs through a distributed notification, and each switch logs to
/// `perf.log` in the data folder when panes were unparked, resized and revealed, and the
/// longest the main thread went without running its loop.
enum PerfProbe {
    static let isEnabled = ProcessInfo.processInfo.environment["NEMS_PERF_PROBE"] == "1"
        && ProcessInfo.processInfo.environment["NEMS_DATA_DIR"] != nil

    private static var switchStartedAt: ContinuousClock.Instant?
    private static var lastBeat: ContinuousClock.Instant?
    private static var longestGap: Duration = .zero
    private static var longestGapEnd: Duration = .zero
    private static var heartbeat: Timer?
    private static let file: FileHandle? = {
        guard let dir = ProcessInfo.processInfo.environment["NEMS_DATA_DIR"] else { return nil }
        let path = (dir as NSString).appendingPathComponent("perf.log")
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    /// From launch: every main-thread stall over 40 ms for a minute, between the phase
    /// events, so a slow startup shows where its time went.
    static func launchStarted() {
        guard isEnabled else { return }
        switchStartedAt = .now
        write("launch")
        var last = ContinuousClock.now
        let started = last
        let timer = Timer(timeInterval: 0.005, repeats: true) { timer in
            MainActor.assumeIsolated {
                let now = ContinuousClock.now
                let gap = now - last
                if gap > .milliseconds(40) {
                    write("STALL \(Int(gap / .milliseconds(1))) ms")
                }
                last = now
                if now - started > .seconds(90) { timer.invalidate() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    static func start(model: AppModel) {
        guard isEnabled else { return }
        // Presses "Restart" on the restore sheet with every command checked.
        DistributedNotificationCenter.default().addObserver(forName: .init("dev.nems.perf.restoreAll"), object: nil, queue: .main) { note in
            // Object "none": closes the sheet without restarting anything.
            let none = note.object as? String == "none"
            MainActor.assumeIsolated {
                guard let offer = model.restoreOffer else { return write("no restore offer") }
                write("restore \(none ? "none of" : "all") \(offer.items.count)")
                model.finishRestore(restarting: none ? [] : Set(offer.items.map(\.paneID)), alwaysRestart: false)
                write("restore all returned")
            }
        }
        // How responsive the main thread is: a 4 ms timer for 10 s; how late it fires.
        DistributedNotificationCenter.default().addObserver(forName: .init("dev.nems.perf.latency"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if switchStartedAt == nil { switchStartedAt = .now }
                var gaps: [Double] = []
                var last = ContinuousClock.now
                let started = last
                let timer = Timer(timeInterval: 0.004, repeats: true) { timer in
                    MainActor.assumeIsolated {
                        let now = ContinuousClock.now
                        gaps.append(Double((now - last) / .microseconds(1)) / 1000)
                        last = now
                        guard now - started > .seconds(10) else { return }
                        timer.invalidate()
                        let sorted = gaps.sorted()
                        let pick = { (q: Double) in sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))] }
                        let blocked = gaps.filter { $0 > 8 }.reduce(0, +)
                        let over16 = gaps.filter { $0 > 16 }.count
                        write(String(format: "latency: p50 %.1f ms, p95 %.1f ms, p99 %.1f ms, max %.0f ms; gaps >16 ms: %d; time in gaps >8 ms: %.0f%%",
                                     pick(0.5), pick(0.95), pick(0.99), sorted.last ?? 0, over16, blocked / 100))
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("dev.nems.perf.check"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                if switchStartedAt == nil { switchStartedAt = .now }
                write("check: restarting \(model.restartPhases.count) of \(model.restartRoundTotal)")
                checkPlacement(model: model)
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("dev.nems.perf.selectTab"), object: nil, queue: .main) { note in
            let index = Int(note.object as? String ?? "") ?? 0
            MainActor.assumeIsolated {
                switchStartedAt = .now
                longestGap = .zero
                lastBeat = .now
                write("select tab \(index)")
                model.selectTab(at: index)
                startHeartbeat()
                Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        write("longest main-thread stall \(Int(longestGap / .milliseconds(1))) ms, ending at +\(Int(longestGapEnd / .milliseconds(1))) ms")
                        heartbeat?.invalidate()
                        heartbeat = nil
                    }
                }
            }
        }
    }

    /// Where each pane of the selected tab has its terminal: on screen, parked or nowhere.
    private static func checkPlacement(model: AppModel) {
        guard let tab = model.selectedTab else { return }
        for pane in tab.root.panes {
            guard let view = model.registry.existingTerminal(pane.id)?.view else { continue }
            let place = TerminalParking.shared.isParked(view) ? "PARKED"
                : view.window == nil ? "NO WINDOW" : view.superview == nil ? "NO HOST" : "on screen"
            let terminal = model.registry.existingTerminal(pane.id)
            let badge = model.restartPhases[pane.id].map { $0 == .queued ? "Waiting to restart" : "Restarting" }
                ?? (terminal?.attachState != .attached ? "Connecting" : "none")
            write("pane \(pane.id.uuidString.prefix(4)): \(place) \(Int(view.frame.width))x\(Int(view.frame.height)) badge: \(badge)")
        }
    }

    static func event(_ text: @autoclosure () -> String) {
        guard isEnabled, switchStartedAt != nil else { return }
        write(text())
    }

    private static func startHeartbeat() {
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: 0.004, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = ContinuousClock.now
                if let lastBeat, now - lastBeat > longestGap {
                    longestGap = now - lastBeat
                    longestGapEnd = switchStartedAt.map { now - $0 } ?? .zero
                }
                lastBeat = now
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private static func write(_ text: String) {
        let ms = switchStartedAt.map { Int((ContinuousClock.now - $0) / .milliseconds(1)) } ?? 0
        file?.seekToEndOfFile()
        file?.write(Data("+\(ms)ms \(text)\n".utf8))
    }
}
#endif
