import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Local midnight in offset timezones")
struct LocalMidnightTests {
    private func day(_ timestamp: String, offsetMinutes: Int) throws -> String {
        var cache: [String: Int64] = [:]
        let bucket = try #require(TranscriptIngestor.minuteEpoch(fromTimestamp: timestamp, cache: &cache))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: offsetMinutes * 60))
        return TokenLedger.dayKey(for: Date(timeIntervalSince1970: TimeInterval(bucket)), calendar: calendar)
    }

    @Test("Ten minutes after midnight at UTC+5:30 is the new day")
    func halfHourOffset() throws {
        // 18:40 UTC on the 9th is 00:10 on the 10th at UTC+5:30.
        #expect(try day("2026-06-09T18:40:12.345Z", offsetMinutes: 330) == "2026-06-10")
        // 18:20 UTC is still 23:50 on the 9th.
        #expect(try day("2026-06-09T18:20:00Z", offsetMinutes: 330) == "2026-06-09")
    }

    @Test("Quarter-hour and other half-hour offsets")
    func otherOffsets() throws {
        // UTC+5:45: midnight is 18:15 UTC.
        #expect(try day("2026-06-09T18:16:00Z", offsetMinutes: 345) == "2026-06-10")
        // UTC+9:30: midnight is 14:30 UTC.
        #expect(try day("2026-06-09T14:31:00Z", offsetMinutes: 570) == "2026-06-10")
        // UTC-3:30: midnight is 03:30 UTC.
        #expect(try day("2026-06-10T03:29:00Z", offsetMinutes: -210) == "2026-06-09")
    }

    @Test("Timestamps with a numeric offset are converted, not read as UTC")
    func numericOffset() {
        var cache: [String: Int64] = [:]
        let utc = TranscriptIngestor.minuteEpoch(fromTimestamp: "2026-06-09T18:40:00Z", cache: &cache)
        let offset = TranscriptIngestor.minuteEpoch(fromTimestamp: "2026-06-10T00:10:00+05:30", cache: &cache)
        #expect(utc != nil)
        #expect(utc == offset)
    }

    @Test("Live 5-hour blocks still start on the UTC hour")
    func blocksStartOnTheHour() {
        let tenAM = Int64(TranscriptIngestor.daysFromCivil(year: 2026, month: 6, day: 10)) * 86400 + 10 * 3600
        var totals = TokenTotals.zero
        totals.outputTokens = 100
        let blocks = TokenLedger.computeBlocks(hourBuckets: [
            tenAM + 23 * 60: (totals, [:]),
            tenAM + 40 * 60: (totals, [:]),
        ])
        #expect(blocks.count == 1)
        #expect(blocks.first?.start == Date(timeIntervalSince1970: TimeInterval(tenAM)))
        #expect(blocks.first?.totals.outputTokens == 200)
    }
}
