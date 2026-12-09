import ControlTowerCore
import Foundation

// MARK: - Token Ledger Store (Observable)

/// App-side observable wrapper around `TokenLedger`. Views read `snapshot`;
/// refreshes are incremental (steady-state is a stat pass over the roots).
@MainActor
@Observable
final class TokenLedgerStore {
    private(set) var snapshot: LedgerSnapshot?
    private(set) var codexLedger: CodexLedgerSnapshot?
    private(set) var codexSnapshot: CodexCostScanner.CostSnapshot?
    private(set) var combinedSnapshot: CombinedUsageSnapshot?
    private(set) var isLoading = false

    private var refreshTask: Task<Void, Never>?
    private var pendingRefresh = false

    /// Refreshes the snapshot. Calls arriving while a scan is in flight are
    /// coalesced into one trailing scan so no change notification is lost.
    func refresh(force: Bool = false) {
        guard self.refreshTask == nil else {
            self.pendingRefresh = true
            return
        }
        self.isLoading = self.snapshot == nil
        self.refreshTask = Task { [weak self] in
            async let result = TokenLedger.shared.snapshot(forceScan: force)
            async let codexResult = CodexLedger.shared.snapshot(forceScan: force)
            let (claude, codex) = await (result, codexResult)
            guard let self else { return }
            self.snapshot = claude
            self.codexLedger = codex
            self.codexSnapshot = CodexCostScanner.adapt(codex)
            self.combinedSnapshot = CombinedUsageSnapshot.build(snapshots: [.claude: claude, .codex: codex.analytics])
            self.isLoading = false
            self.refreshTask = nil
            if self.pendingRefresh {
                self.pendingRefresh = false
                self.refresh(force: true)
            }
        }
    }

    func refreshAndWait(force: Bool = false) async {
        self.refresh(force: force)
        await self.refreshTask?.value
    }

    /// Drill-down for one heatmap day.
    func dayDetail(_ date: String, provider: ProviderID = .claude) async -> LedgerDayDetail? {
        if provider == .codex { return await CodexLedger.shared.dayDetail(date: date) }
        return await TokenLedger.shared.dayDetail(date: date)
    }

    func combinedDayDetail(_ date: String) async -> LedgerDayDetail? {
        async let claude = TokenLedger.shared.dayDetail(date: date)
        async let codex = CodexLedger.shared.dayDetail(date: date)
        let details = await [claude, codex].compactMap { $0 }
        return CombinedUsageSnapshot.mergeDayDetails(details, date: date)
    }
}
