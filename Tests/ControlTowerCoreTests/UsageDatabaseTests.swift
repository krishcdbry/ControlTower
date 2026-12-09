import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Usage database")
struct UsageDatabaseTests {
    @Test("Snapshots are saved and read back")
    func recordsAndReadsSnapshots() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ct-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try UsageDatabase.open(at: dir.appendingPathComponent("usage.db"))
        let snapshot = UsageSnapshot(
            providerID: .claude,
            primary: RateWindow(usedPercent: 12, label: "Session"),
            secondary: RateWindow(usedPercent: 4, label: "Weekly"),
            updatedAt: Date()
        )
        try await db.recordUsage(snapshot)

        let latest = try #require(try await db.latestUsage(provider: .claude))
        #expect(latest.primaryUsedPercent == 12)
        #expect(latest.secondaryUsedPercent == 4)

        let pruned = try await db.pruneUsageRecords(olderThan: Date().addingTimeInterval(60))
        #expect(pruned == 1)
    }
}
