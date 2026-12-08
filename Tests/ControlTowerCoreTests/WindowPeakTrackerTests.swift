import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Window peak tracking")
struct WindowPeakTrackerTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { self.start.addingTimeInterval(minutes * 60) }

    @Test("After a reset, the finished window's peak is kept")
    func keepsPeakAcrossReset() {
        var tracker = WindowPeakTracker()
        let firstReset = at(300)
        tracker.observe(provider: .antigravity, label: "Gemini 4 Neon", usedPercent: 20, resetsAt: firstReset, now: at(60))
        tracker.observe(provider: .antigravity, label: "Gemini 4 Neon", usedPercent: 62, resetsAt: firstReset, now: at(240))
        #expect(tracker.lastWindow(provider: .antigravity, label: "Gemini 4 Neon", now: at(240)) == nil)

        // Next reading is after the reset: low usage, new reset time.
        tracker.observe(provider: .antigravity, label: "Gemini 4 Neon", usedPercent: 0.4, resetsAt: at(600), now: at(310))
        let last = tracker.lastWindow(provider: .antigravity, label: "Gemini 4 Neon", now: at(310))
        #expect(last?.peakPercent == 62)
        #expect(last?.endedAt == firstReset)
    }

    @Test("An unused limit whose reset time drifts later stays one window")
    func driftingUnusedWindowIsNotAReset() {
        var tracker = WindowPeakTracker()
        for minute in stride(from: 0.0, through: 60, by: 5) {
            // "Resets in 5 hours" from every reading, with no usage.
            tracker.observe(provider: .antigravity, label: "Claude Opus 5.5", usedPercent: 0, resetsAt: at(minute + 300), now: at(minute))
        }
        #expect(tracker.lastWindow(provider: .antigravity, label: "Claude Opus 5.5", now: at(60)) == nil)
    }

    @Test("A window with no usage does not replace the last real peak")
    func emptyWindowKeepsEarlierPeak() {
        var tracker = WindowPeakTracker()
        tracker.observe(provider: .claude, label: "Session", usedPercent: 45, resetsAt: at(300), now: at(100))
        tracker.observe(provider: .claude, label: "Session", usedPercent: 0, resetsAt: at(600), now: at(305))
        tracker.observe(provider: .claude, label: "Session", usedPercent: 0, resetsAt: at(900), now: at(605))
        #expect(tracker.lastWindow(provider: .claude, label: "Session", now: at(605))?.peakPercent == 45)
    }

    @Test("Old windows are not shown")
    func hidesStaleWindows() {
        var tracker = WindowPeakTracker()
        tracker.observe(provider: .claude, label: "Session", usedPercent: 45, resetsAt: at(300), now: at(100))
        tracker.observe(provider: .claude, label: "Session", usedPercent: 1, resetsAt: at(4000), now: at(3800))
        #expect(tracker.lastWindow(provider: .claude, label: "Session", now: at(3800)) == nil)
    }

    @Test("Limits are tracked separately and survive encoding")
    func separateLimitsAndCodable() throws {
        var tracker = WindowPeakTracker()
        tracker.observe(provider: .claude, label: "Weekly", usedPercent: 30, resetsAt: at(300), now: at(10))
        tracker.observe(provider: .claude, label: "Session", usedPercent: 80, resetsAt: at(100), now: at(10))
        tracker.observe(provider: .claude, label: "Session", usedPercent: 2, resetsAt: at(400), now: at(110))

        let decoded = try JSONDecoder().decode(WindowPeakTracker.self, from: JSONEncoder().encode(tracker))
        #expect(decoded == tracker)
        #expect(decoded.lastWindow(provider: .claude, label: "Session", now: at(110))?.peakPercent == 80)
        #expect(decoded.lastWindow(provider: .claude, label: "Weekly", now: at(110)) == nil)
    }
}
