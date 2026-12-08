import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Claude usage parsing")
struct ClaudeUsageParsingTests {
    private let esc = "\u{1b}"

    /// Shaped like Claude Code 2.1's /usage panel: colours, cursor moves, no
    /// "Current session" line, a per-model week, and a "What's contributing"
    /// section full of unrelated percentages.
    private var currentPanel: String {
        """
        \(esc)[?2026h\(esc)[2K\(esc)[1A Settings  Status   Config   \(esc)[7m Usage \(esc)[27m  Stats
        Session
        Total cost:            $0.0000
        \(esc)[1mCurrent week (all models)\(esc)[22m
        \(esc)[38;5;69m██\(esc)[39m\(esc)[1C4% used
        Resets Dec 15 at 7:30am (Europe/London)
        What's contributing to your usage?
        Approximate · sessions on this machine only
        Refreshing…
        \(esc)[1mCurrent week (Fable)\(esc)[22m
        █\(esc)[1C2% used
        Resets Dec 15 at 7:29am (Europe/London)
        Usage credits are off · /usage-credits to turn them on
        Last 24h · shares overlap
        95%  Start fresh when you switch tasks · run /clear
        34%  Turn off MCP servers you don't use
        \(esc)[?2026l
        """
    }

    @Test("Current panel without a session line parses weekly and per-model limits")
    func parsesCurrentPanel() throws {
        let snapshot = try ClaudeCLIStrategy.parseUsageOutput(usageText: self.currentPanel, statusText: nil)
        #expect(snapshot.primary == nil)
        #expect(snapshot.secondary?.usedPercent == 4)
        #expect(snapshot.secondary?.resetDescription == "Resets Dec 15 at 7:30am (Europe/London)")
        #expect(snapshot.secondary?.resetsAt != nil)
        #expect(snapshot.tertiary?.label == "Fable")
        #expect(snapshot.tertiary?.usedPercent == 2)
    }

    @Test("Older panels with a session line and 'left' percentages still parse")
    func parsesOlderPanel() throws {
        let text = """
        Settings: Status  Config  Usage
        Current session
        ███████ 37% used
        Resets 4pm (America/New_York)
        Current week (all models)
        12% left
        Resets Jan 2 at 9am (America/New_York)
        Current week (Sonnet only)
        5% used
        """
        let snapshot = try ClaudeCLIStrategy.parseUsageOutput(usageText: text, statusText: nil)
        #expect(snapshot.primary?.usedPercent == 37)
        #expect(snapshot.primary?.label == "Session")
        #expect(snapshot.secondary?.usedPercent == 88)
        #expect(snapshot.tertiary?.label == "Sonnet")
        #expect(snapshot.tertiary?.usedPercent == 5)
    }

    @Test("A redrawn panel keeps the latest value")
    func keepsLatestRedraw() throws {
        let text = "Current week (all models) █ 3% used Resets Dec 15 at 7:30am (UTC) Refreshing… "
            + "Current week (all models) █ 4% used Resets Dec 15 at 7:30am (UTC)"
        let snapshot = try ClaudeCLIStrategy.parseUsageOutput(usageText: text, statusText: nil)
        #expect(snapshot.secondary?.usedPercent == 4)
    }

    @Test("Output without limits is an error, not 0%")
    func rejectsOutputWithoutLimits() {
        #expect(throws: ProviderFetchError.self) {
            _ = try ClaudeCLIStrategy.parseUsageOutput(usageText: "Welcome to Claude Code 95% done", statusText: nil)
        }
    }

    @Test("OAuth usage: unknown per-model window and malformed extras")
    func parsesOAuthUsage() throws {
        let json = """
        {
          "five_hour": {"utilization": 12.5, "resets_at": "2026-12-09T10:00:00Z"},
          "seven_day": {"utilization": "4", "resets_at": "2026-12-15T02:00:00.000Z"},
          "seven_day_opus": null,
          "seven_day_fable": {"utilization": 2, "resets_at": "2026-12-15T02:00:00Z"},
          "extra_usage": {"is_enabled": "maybe"},
          "something_new": [1, 2, 3]
        }
        """
        let snapshot = try ClaudeOAuthStrategy.snapshot(fromUsageJSON: Data(json.utf8))
        #expect(snapshot.primary?.usedPercent == 12.5)
        #expect(snapshot.secondary?.usedPercent == 4)
        #expect(snapshot.secondary?.resetsAt != nil)
        #expect(snapshot.tertiary?.label == "Fable")
        #expect(snapshot.tertiary?.usedPercent == 2)
        #expect(snapshot.cost == nil)
    }

    /// Opt-in check against a real capture of `claude` /usage on this machine:
    /// CT_CLAUDE_USAGE_CAPTURE=/path/to/raw.bin swift test --filter ClaudeUsageParsing
    @Test(
        "Real capture parses",
        .enabled(if: ProcessInfo.processInfo.environment["CT_CLAUDE_USAGE_CAPTURE"] != nil)
    )
    func parsesRealCapture() throws {
        let path = try #require(ProcessInfo.processInfo.environment["CT_CLAUDE_USAGE_CAPTURE"])
        let raw = String(decoding: try Data(contentsOf: URL(fileURLWithPath: path)), as: UTF8.self)
        let snapshot = try ClaudeCLIStrategy.parseUsageOutput(usageText: raw, statusText: nil)
        #expect(snapshot.secondary != nil)
        print("weekly=\(snapshot.secondary?.usedPercent ?? -1) reset=\(snapshot.secondary?.resetDescription ?? "nil") model=\(snapshot.tertiary?.label ?? "nil") \(snapshot.tertiary?.usedPercent ?? -1)")
    }
}
