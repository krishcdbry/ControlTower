import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Usage alerts")
struct UsageAlertTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ minutes: Double) -> Date { self.start.addingTimeInterval(minutes * 60) }
    private let all = UsageAlertSettings()

    private func reading(
        _ tracker: inout UsageAlertTracker,
        _ percent: Double,
        resetsAt: Double? = 300,
        at minute: Double,
        settings: UsageAlertSettings? = nil
    ) -> [UsageAlert.Kind] {
        tracker.evaluate(
            provider: .claude,
            label: "Session",
            usedPercent: percent,
            resetsAt: resetsAt.map { self.at($0) },
            settings: settings ?? self.all,
            now: self.at(minute)
        ).map(\.kind)
    }

    @Test("The first reading only records; nothing is announced at install")
    func firstReadingIsSilent() {
        var tracker = UsageAlertTracker()
        #expect(reading(&tracker, 92, at: 0).isEmpty)
        // 90 was already passed before we started watching.
        #expect(reading(&tracker, 93, at: 5).isEmpty)
        #expect(reading(&tracker, 96, at: 10) == [.warning(threshold: 95)])
    }

    @Test("Each threshold fires once per window, highest only on a jump")
    func thresholdsFireOnce() {
        var tracker = UsageAlertTracker()
        _ = reading(&tracker, 10, at: 0)
        #expect(reading(&tracker, 82, at: 5) == [.warning(threshold: 80)])
        #expect(reading(&tracker, 85, at: 10).isEmpty)
        // Jumping past 90 and 95 at once announces only 95.
        #expect(reading(&tracker, 97, at: 15) == [.warning(threshold: 95)])
        #expect(reading(&tracker, 98, at: 20).isEmpty)
    }

    @Test("Used up fires once, and a reset after it fires once")
    func depletedThenRestored() {
        var tracker = UsageAlertTracker()
        _ = reading(&tracker, 50, at: 0)
        #expect(reading(&tracker, 100, at: 60) == [.depleted])
        #expect(reading(&tracker, 100, at: 120).isEmpty)
        // The window resets: new reset time, usage back near zero.
        #expect(reading(&tracker, 2, resetsAt: 600, at: 305) == [.restored])
        // The new window can warn again.
        #expect(reading(&tracker, 81, resetsAt: 600, at: 400) == [.warning(threshold: 80)])
    }

    @Test("A reset without having been used up is not announced")
    func plainResetIsQuiet() {
        var tracker = UsageAlertTracker()
        _ = reading(&tracker, 10, at: 0)
        _ = reading(&tracker, 85, at: 100)
        #expect(reading(&tracker, 1, resetsAt: 600, at: 305).isEmpty)
    }

    @Test("Disabled alerts stay quiet, and enabling one later does not replay the past")
    func respectsSettings() {
        var tracker = UsageAlertTracker()
        let only90 = UsageAlertSettings(warningThresholds: [90], depleted: false, restored: false)
        _ = reading(&tracker, 10, at: 0, settings: only90)
        #expect(reading(&tracker, 85, at: 5, settings: only90).isEmpty)
        #expect(reading(&tracker, 91, at: 10, settings: only90) == [.warning(threshold: 90)])
        #expect(reading(&tracker, 100, at: 15, settings: only90).isEmpty)
        // Turning 80% on afterwards does not announce the earlier crossing.
        #expect(reading(&tracker, 100, at: 20).isEmpty)
    }

    @Test("Limits without reset times start over after a sharp drop")
    func noResetTime() {
        var tracker = UsageAlertTracker()
        _ = reading(&tracker, 10, resetsAt: nil, at: 0)
        #expect(reading(&tracker, 100, resetsAt: nil, at: 5) == [.depleted])
        #expect(reading(&tracker, 5, resetsAt: nil, at: 10) == [.restored])
    }

    @Test("An unused limit whose reset time drifts later is not a reset")
    func driftingResetTime() {
        var tracker = UsageAlertTracker()
        for minute in stride(from: 0.0, through: 60, by: 5) {
            #expect(reading(&tracker, 0, resetsAt: minute + 300, at: minute).isEmpty)
        }
    }

    @Test("Alert text names the provider, limit and reset time")
    func alertText() {
        let alert = UsageAlert(
            kind: .warning(threshold: 90),
            provider: .antigravity,
            label: "Gemini 4 Neon",
            usedPercent: 91.6,
            resetsAt: at(130)
        )
        #expect(alert.title == "Antigravity Gemini 4 Neon at 90%")
        #expect(alert.body(now: at(0)) == "92% used. Resets in 2h 10m.")
        #expect(alert.identifier == "antigravity|Gemini 4 Neon|warning-90")
    }

    @Test("State survives a restart")
    func codable() throws {
        var tracker = UsageAlertTracker()
        _ = reading(&tracker, 10, at: 0)
        _ = reading(&tracker, 82, at: 5)
        var restored = try JSONDecoder().decode(UsageAlertTracker.self, from: JSONEncoder().encode(tracker))
        #expect(restored == tracker)
        #expect(reading(&restored, 84, at: 10).isEmpty)
    }
}

@Suite("Weekly summary schedule")
struct WeeklySummaryScheduleTests {
    private let utc = TimeZone(identifier: "UTC")!

    private func date(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        return formatter.date(from: text)!
    }

    @Test("Due from Monday 9:00 on, once per week")
    func dueOncePerWeek() {
        // 2026-12-07 is a Monday.
        #expect(WeeklySummarySchedule.dueWeek(now: date("2026-12-07T08:59:00Z"), lastSentWeek: "2026-W49", timeZone: utc) == nil)
        let week = WeeklySummarySchedule.dueWeek(now: date("2026-12-07T09:00:00Z"), lastSentWeek: "2026-W49", timeZone: utc)
        #expect(week == "2026-W50")
        #expect(WeeklySummarySchedule.dueWeek(now: date("2026-12-09T12:00:00Z"), lastSentWeek: week, timeZone: utc) == nil)
        // A Mac asleep on Monday still gets the summary later that week.
        #expect(WeeklySummarySchedule.dueWeek(now: date("2026-12-10T12:00:00Z"), lastSentWeek: "2026-W49", timeZone: utc) == "2026-W50")
    }

    @Test("Summary text")
    func summaryText() {
        var claude = TokenTotals.zero
        claude.inputTokens = 3_900_000_000
        claude.costUSD = 4000.4
        var codex = TokenTotals.zero
        codex.inputTokens = 150_000_000
        codex.costUSD = 147.2
        var total = claude
        total.add(codex)
        let text = WeeklySummarySchedule.body(totals: total, byProvider: [.claude: claude, .codex: codex])
        #expect(text.hasPrefix("4.05B tokens, about $4"))
        #expect(text.contains("148 in estimated API cost"))
        #expect(text.hasSuffix("(Claude 3.90B, Codex 150.0M)."))
    }
}
