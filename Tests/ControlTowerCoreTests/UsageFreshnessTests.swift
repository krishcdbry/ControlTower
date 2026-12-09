import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Usage freshness")
struct UsageFreshnessTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func ago(_ minutes: Double) -> Date { self.now.addingTimeInterval(-minutes * 60) }

    private func snapshot(updated: Date, session: (Double, Date?)? = nil, weekly: (Double, Date?)? = nil) -> UsageSnapshot {
        UsageSnapshot(
            providerID: .claude,
            primary: session.map { RateWindow(usedPercent: $0.0, resetsAt: $0.1, label: "Session") },
            secondary: weekly.map { RateWindow(usedPercent: $0.0, resetsAt: $0.1, label: "Weekly") },
            updatedAt: updated
        )
    }

    @Test("A recent reading with no refresh error is live")
    func live() {
        let reading = snapshot(updated: ago(3), session: (40, nil))
        #expect(reading.freshness(now: now, refreshError: nil, staleAfter: 600) == .live)
    }

    @Test("A failed refresh makes the kept reading out of date")
    func failedRefresh() {
        let reading = snapshot(updated: ago(3), session: (40, nil))
        #expect(reading.freshness(now: now, refreshError: "Claude CLI timed out", staleAfter: 600)
            == .outOfDate(since: ago(3), reason: "Claude CLI timed out"))
    }

    @Test("An old reading is out of date even without an error")
    func oldReading() {
        let reading = snapshot(updated: ago(45), session: (40, nil))
        #expect(reading.freshness(now: now, refreshError: nil, staleAfter: 600) == .outOfDate(since: ago(45), reason: nil))
    }

    @Test("Out of date after two and a half refresh intervals, never under 10 minutes")
    func staleThreshold() {
        #expect(UsageFreshness.staleAfter(refreshInterval: 60) == 600)
        #expect(UsageFreshness.staleAfter(refreshInterval: 900) == 2250)
    }

    @Test("Limits that reset since the reading no longer count")
    func resetSinceReading() {
        // Session (80%) reset 10 minutes ago; weekly (30%) resets tomorrow.
        let reading = snapshot(
            updated: ago(120),
            session: (80, ago(10)),
            weekly: (30, now.addingTimeInterval(86_400))
        )
        #expect(reading.primary?.hasReset(asOf: now) == true)
        #expect(reading.currentHighestUsagePercent(now: now) == 30)

        let allReset = snapshot(updated: ago(400), session: (80, ago(10)))
        #expect(allReset.hasUsageWindows)
        #expect(allReset.currentHighestUsagePercent(now: now) == nil)
    }

    @Test("Limits without reset times are never treated as reset")
    func noResetTime() {
        let reading = snapshot(updated: ago(120), session: (55, nil))
        #expect(reading.currentHighestUsagePercent(now: now) == 55)
    }

    @Test("Ages read naturally")
    func ages() {
        #expect(UsageAge.describe(ago(0.5), now: now) == "just now")
        #expect(UsageAge.describe(ago(4), now: now) == "4 min ago")
        #expect(UsageAge.describe(ago(130), now: now) == "2 h ago")
        #expect(UsageAge.describe(ago(30 * 60), now: now) == "yesterday")
        #expect(UsageAge.describe(ago(72 * 60), now: now) == "3 days ago")
    }
}
