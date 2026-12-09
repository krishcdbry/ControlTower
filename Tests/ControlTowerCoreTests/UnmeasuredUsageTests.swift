import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Copilot quotas")
struct CopilotQuotaTests {
    private func json(_ text: String) -> Data { Data(text.utf8) }

    @Test("Copilot Free: chat and completions quotas, no premium requests")
    func freePlan() throws {
        let snapshot = try CopilotQuota.snapshot(from: json("""
        {"login":"dev","copilot_plan":"individual","access_type_sku":"free_limited_copilot",
         "quota_reset_date_utc":"2027-01-01T00:00:00.000Z",
         "quota_snapshots":{
           "chat":{"entitlement":200,"remaining":150,"percent_remaining":75.0,"unlimited":false},
           "completions":{"entitlement":2000,"remaining":2000,"percent_remaining":100.0,"unlimited":false},
           "premium_interactions":{"entitlement":0,"remaining":0,"percent_remaining":0.0,"unlimited":false}}}
        """), email: nil, authMethod: "gh-cli")
        #expect(snapshot.identity?.plan == "Copilot Free")
        #expect(snapshot.primary?.label == "Chat")
        #expect(snapshot.primary?.usedPercent == 25)
        #expect(snapshot.primary?.limitMessages == 200)
        #expect(snapshot.secondary?.label == "Completions")
        #expect(snapshot.secondary?.usedPercent == 0)
        #expect(snapshot.tertiary == nil)
        #expect(snapshot.primary?.resetsAt == ISO8601DateFormatter().date(from: "2027-01-01T00:00:00Z"))
    }

    @Test("Paid plan: premium requests shown, unlimited quotas left out")
    func paidPlan() throws {
        let snapshot = try CopilotQuota.snapshot(from: json("""
        {"copilot_plan":"individual","access_type_sku":"monthly_subscriber_copilot_pro",
         "quota_reset_date":"2026-12-31",
         "quota_snapshots":{
           "chat":{"unlimited":true,"entitlement":0},
           "completions":{"unlimited":true,"entitlement":0},
           "premium_interactions":{"entitlement":300,"remaining":255,"percent_remaining":85.0,"unlimited":false}}}
        """), email: nil, authMethod: "gh-cli")
        #expect(snapshot.identity?.plan == "Copilot Pro")
        #expect(snapshot.primary?.label == "Premium requests")
        #expect(snapshot.primary?.usedPercent == 15)
        #expect(snapshot.secondary == nil)
        #expect(snapshot.primary?.resetsAt != nil)
    }

    @Test("Everything unlimited means no limits, not 0%")
    func allUnlimited() throws {
        let snapshot = try CopilotQuota.snapshot(from: json("""
        {"copilot_plan":"business","access_type_sku":"copilot_for_business_seat",
         "quota_snapshots":{"chat":{"unlimited":true},"completions":{"unlimited":true}}}
        """), email: nil, authMethod: "gh-cli")
        #expect(!snapshot.hasUsageWindows)
        #expect(snapshot.identity?.plan == "Copilot Business")
    }

    @Test("Plan names")
    func planNames() {
        #expect(CopilotQuota.planName(sku: "free_limited_copilot", plan: "individual") == "Copilot Free")
        #expect(CopilotQuota.planName(sku: "copilot_pro_plus_monthly", plan: "individual") == "Copilot Pro+")
        #expect(CopilotQuota.planName(sku: "yearly_subscriber_copilot_pro", plan: "individual") == "Copilot Pro")
        #expect(CopilotQuota.planName(sku: nil, plan: "enterprise") == "Copilot Enterprise")
    }
}

@Suite("No invented 0% readings")
struct UnmeasuredUsageTests {
    @Test("Gemini API key without rate-limit headers reports no limit")
    func geminiApiKeyWithoutHeaders() {
        #expect(!GeminiCLIStrategy.apiKeySnapshot(limit: nil, remaining: nil).hasUsageWindows)
        let measured = GeminiCLIStrategy.apiKeySnapshot(limit: "60", remaining: "45")
        #expect(measured.primary?.usedPercent == 25)
    }

    @Test("Antigravity without model quotas reports no limit")
    func antigravityWithoutQuotas() {
        let snapshot = AntigravityCLIStrategy.buildSnapshot(models: [], email: nil, plan: "Pro")
        #expect(!snapshot.hasUsageWindows)
        #expect(snapshot.identity?.plan == "Pro")
    }
}
