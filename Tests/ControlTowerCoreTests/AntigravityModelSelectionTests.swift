import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Antigravity model selection")
struct AntigravityModelSelectionTests {
    private func quota(_ label: String, remaining: Double) -> ModelQuota {
        ModelQuota(label: label, modelId: label, remainingFraction: remaining, resetTime: nil)
    }

    @Test("Variants collapse into one family each, fullest variant wins")
    func groupsVariantsByFamily() {
        let selected = AntigravityCLIStrategy.selectModels([
            quota("Gemini 4 Neon (High)", remaining: 0.9),
            quota("Gemini 4 Neon (Low)", remaining: 0.4),
            quota("Claude Opus 5.5 (High)", remaining: 0.7),
        ])
        #expect(selected.map(\.label) == ["Gemini 4 Neon", "Claude Opus 5.5"])
        #expect(selected.first?.remainingPercent == 40)
    }

    @Test("With equal usage, each vendor shows before a second family of the same vendor")
    func mixesVendorsOnTies() {
        let selected = AntigravityCLIStrategy.selectModels([
            quota("Gemini 4 Neon (High)", remaining: 1),
            quota("Gemini 4 Carbon (High)", remaining: 1),
            quota("Orchestrator (Neon)", remaining: 1),
            quota("Claude Opus 5.5 (Low)", remaining: 1),
            quota("Claude Sonnet 5.5 (Low)", remaining: 1),
        ])
        #expect(selected.prefix(3).map(\.label) == ["Gemini 4 Neon", "Claude Opus 5.5", "Gemini 4 Carbon"])
        #expect(!selected.contains { $0.label.hasPrefix("Orchestrator") })
    }
}
