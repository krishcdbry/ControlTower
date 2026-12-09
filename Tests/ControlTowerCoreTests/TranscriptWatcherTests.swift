import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Change debouncer")
struct ChangeDebouncerTests {
    /// Feeds one event per `every` seconds until `until`, firing whenever a
    /// deadline passes before the next event, and returns the fire times.
    private func simulate(_ debouncer: ChangeDebouncer, every step: Double, until end: Double) -> [Double] {
        var debouncer = debouncer
        var deadline: Double?
        var fires: [Double] = []
        for t in stride(from: 0.0, to: end, by: step) {
            if let due = deadline, due <= t {
                fires.append(due)
                debouncer.didFire()
                deadline = nil
            }
            deadline = debouncer.eventOccurred(at: t)
        }
        if let deadline { fires.append(deadline) }
        return fires
    }

    @Test("A single event fires after the quiet period")
    func singleEvent() {
        var debouncer = ChangeDebouncer(quietPeriod: 2, maxDelay: 5)
        #expect(debouncer.eventOccurred(at: 10) == 12)
        #expect(debouncer.hasPendingEvents)
        debouncer.didFire()
        #expect(!debouncer.hasPendingEvents)
    }

    @Test("Events that never pause still fire every max delay")
    func steadyEvents() {
        let fires = simulate(ChangeDebouncer(quietPeriod: 2, maxDelay: 5), every: 1, until: 20)
        #expect(fires == [5, 10, 15, 20])
    }

    @Test("Without a max delay, events that never pause postpone the update to the end")
    func noMaxDelay() {
        let fires = simulate(ChangeDebouncer(quietPeriod: 2, maxDelay: nil), every: 1, until: 20)
        #expect(fires == [21])
    }

    @Test("Events with pauses fire once per burst")
    func bursts() {
        var debouncer = ChangeDebouncer(quietPeriod: 2, maxDelay: 5)
        _ = debouncer.eventOccurred(at: 0)
        #expect(debouncer.eventOccurred(at: 0.5) == 2.5)
        debouncer.didFire()
        // A new burst starts its own max delay.
        _ = debouncer.eventOccurred(at: 30)
        #expect(debouncer.eventOccurred(at: 34) == 35)
    }
}

#if canImport(CoreServices)
private final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    func record() { lock.withLock { calls += 1 } }
    var count: Int { lock.withLock { calls } }
}

@Suite("Transcript watcher")
struct TranscriptWatcherTests {
    /// Appends to a transcript every 0.1s for five seconds, like a busy session.
    @Test("Reports changes while a session keeps writing", arguments: [1.5, nil] as [Double?])
    func steadyWrites(maxDelay: Double?) async throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("watcher-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let log = CallLog()
        let watcher = try #require(TranscriptWatcher(paths: [folder.path], latency: 0.1, quietPeriod: 1.0, maxDelay: maxDelay) {
            log.record()
        })
        defer { watcher.stop() }
        try await Task.sleep(for: .milliseconds(300))

        // Open, append and close for each line, as Claude Code does. macOS
        // reports a file's new contents when it is closed.
        let file = folder.appendingPathComponent("session.jsonl")
        try Data().write(to: file)
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(#"{"type":"assistant"}"#.utf8 + [0x0A]))
            try handle.close()
            try await Task.sleep(for: .milliseconds(100))
        }
        let whileWriting = log.count
        try await Task.sleep(for: .seconds(2))

        if maxDelay != nil {
            #expect(whileWriting >= 2, "only \(whileWriting) updates during five seconds of writes")
        } else {
            #expect(whileWriting == 0, "waiting for a pause should not fire while writes continue")
        }
        #expect(log.count > whileWriting, "the last writes should be reported once they stop")
    }
}
#endif
