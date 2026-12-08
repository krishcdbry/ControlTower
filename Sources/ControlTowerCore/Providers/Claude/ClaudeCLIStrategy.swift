import Foundation

/// Fetch Claude usage via PTY-based CLI scraping.
/// Runs `claude` in a PTY, sends `/usage`, and parses the TUI output.
public struct ClaudeCLIStrategy: ProviderFetchStrategy, Sendable {
    public let id = "claude-cli"
    public let kind = ProviderFetchKind.cli

    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 20.0) {
        self.timeout = timeout
    }

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        return Self.resolvedBinaryPath() != nil
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        guard let binaryPath = Self.resolvedBinaryPath() else {
            throw ProviderFetchError.commandFailed("Claude CLI not found")
        }

        // Capture /usage output via PTY
        var usageText = try await Self.capture(subcommand: "/usage", binary: binaryPath, timeout: timeout)

        // Check if output looks relevant, retry once if not
        if !Self.usageOutputLooksRelevant(usageText) {
            usageText = try await Self.capture(subcommand: "/usage", binary: binaryPath, timeout: max(timeout, 14))
        }

        // Optionally capture /status for account info
        let statusText = try? await Self.capture(subcommand: "/status", binary: binaryPath, timeout: min(timeout, 12))

        // Reset session after capturing
        await ClaudeCLISession.shared.reset()

        // Parse the captured output
        let snapshot = try Self.parseUsageOutput(usageText: usageText, statusText: statusText)
        return makeResult(usage: snapshot, sourceLabel: "cli")
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        return true
    }

    // MARK: - PTY Capture

    private static func capture(subcommand: String, binary: String, timeout: TimeInterval) async throws -> String {
        let stopOnSubstrings = subcommand == "/usage"
            ? ["Current week", "Current session", "Failed to load usage data"]
            : []
        let idleTimeout: TimeInterval? = subcommand == "/usage" ? nil : 3.0
        // No periodic Enter: the usage panel is a settings dialog, and Enter
        // there acts on the selected control.
        let sendEnterEvery: TimeInterval? = nil

        do {
            return try await ClaudeCLISession.shared.capture(
                subcommand: subcommand,
                binary: binary,
                timeout: timeout,
                idleTimeout: idleTimeout,
                stopOnSubstrings: stopOnSubstrings,
                // The per-model week and later refreshes render after the first label.
                settleAfterStop: subcommand == "/usage" ? 3.0 : 0.25,
                sendEnterEvery: sendEnterEvery
            )
        } catch ClaudeCLISession.SessionError.processExited {
            await ClaudeCLISession.shared.reset()
            throw ProviderFetchError.commandFailed("Claude CLI session exited unexpectedly")
        } catch ClaudeCLISession.SessionError.timedOut {
            throw ProviderFetchError.commandFailed("Claude CLI timed out")
        } catch ClaudeCLISession.SessionError.launchFailed(let msg) {
            throw ProviderFetchError.commandFailed("Failed to launch Claude CLI: \(msg)")
        } catch {
            await ClaudeCLISession.shared.reset()
            throw error
        }
    }

    private static func usageOutputLooksRelevant(_ text: String) -> Bool {
        let normalized = TextParsing.stripANSICodes(text).lowercased().filter { !$0.isWhitespace }
        return normalized.contains("currentsession")
            || normalized.contains("currentweek")
            || normalized.contains("loadingusage")
            || normalized.contains("failedtoloadusagedata")
    }

    // MARK: - Binary Resolution

    private static func resolvedBinaryPath() -> String? {
        let paths = [
            "/usr/local/bin/claude",
            "/opt/homebrew/bin/claude",
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin/claude",
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.claude/local/claude",
        ]

        for path in paths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
        }

        // Try which command
        if let url = CLIExecutor.findExecutable("claude") {
            return url.path
        }

        return nil
    }

    // MARK: - Output Parsing

    /// One limit from the `/usage` panel, e.g. "Current week (all models) ██ 4% used
    /// Resets Dec 15 at 7:30am (Europe/London)".
    struct UsageLine: Equatable {
        /// "session", "all models", or a model name such as "Fable" or "Opus".
        let scope: String
        let usedPercent: Double
        let reset: String?
    }

    static func parseUsageOutput(usageText: String, statusText: String?) throws -> UsageSnapshot {
        let flat = flattenTerminalOutput(usageText)
        guard !flat.isEmpty else {
            throw ProviderFetchError.parseError("Empty usage output")
        }
        if let usageError = extractUsageError(text: flat) {
            throw ProviderFetchError.apiError(usageError)
        }

        let lines = usageLines(in: flat)
        guard !lines.isEmpty else {
            throw ProviderFetchError.parseError("No usage limits in Claude's /usage output")
        }

        let session = lines.last { $0.scope == "session" }
        let weekly = lines.last { $0.scope == "all models" }
        // Per-model weekly limits (Opus, Sonnet, Fable...): show the fullest.
        let modelLines = Dictionary(grouping: lines.filter { $0.scope != "session" && $0.scope != "all models" }, by: \.scope)
            .compactMap { $0.value.last }
        let model = modelLines.max { $0.usedPercent < $1.usedPercent }

        func window(_ line: UsageLine, minutes: Int, label: String) -> RateWindow {
            RateWindow(
                usedPercent: line.usedPercent,
                windowMinutes: minutes,
                resetsAt: parseResetDate(from: line.reset),
                resetDescription: line.reset,
                label: label
            )
        }

        let statusClean = statusText.map { flattenTerminalOutput($0) }
        return UsageSnapshot(
            providerID: .claude,
            primary: session.map { window($0, minutes: 5 * 60, label: "Session") },
            secondary: weekly.map { window($0, minutes: 7 * 24 * 60, label: "Weekly") },
            tertiary: model.map { window($0, minutes: 7 * 24 * 60, label: modelLabel($0.scope)) },
            cost: nil,
            updatedAt: Date(),
            identity: extractIdentity(usageText: flat, statusText: statusClean)
        )
    }

    /// Turns raw TUI output into one line of plain text: escape sequences
    /// (colours, cursor moves, mode switches) become spaces.
    static func flattenTerminalOutput(_ text: String) -> String {
        var result = text
        let patterns = [
            #"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)"#, // OSC (titles, hyperlinks)
            #"\x1b\[[0-9;?<>=]*[ -/]*[@-~]"#, // CSI, including private modes
            #"\x1b[()][A-Za-z0-9]"#, // charset selection
            #"\x1b."#, // anything else
            #"\s+"#,
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Every "Current session" / "Current week (...)" limit in the text, in order.
    /// The panel redraws while it refreshes, so a limit can appear several times;
    /// callers keep the last one.
    static func usageLines(in flat: String) -> [UsageLine] {
        let pattern = #"current\s+(session|week\s*\(([^)]{1,40})\))[^\d%]{0,80}?(\d{1,3}(?:\.\d+)?)\s*%\s*(used|left|remaining)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let ns = flat as NSString
        return regex.matches(in: flat, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            guard let value = Double(ns.substring(with: match.range(at: 3))) else { return nil }
            let kind = ns.substring(with: match.range(at: 4)).lowercased()
            let used = kind == "used" ? value : 100 - value
            let scope: String = match.range(at: 2).location != NSNotFound
                ? ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                : "session"
            let tailStart = match.range.location + match.range.length
            let tail = ns.substring(with: NSRange(location: tailStart, length: min(160, ns.length - tailStart)))
            return UsageLine(
                scope: scope.lowercased() == "all models" ? "all models" : scope,
                usedPercent: max(0, min(100, used)),
                reset: resetText(after: tail)
            )
        }
    }

    /// "Resets Dec 15 at 7:30am (Europe/London)" at the start of `tail`.
    private static func resetText(after tail: String) -> String? {
        let withZone = #"^\s*(resets?\s+[^()]{1,60}?\([^)]{1,40}\))"#
        let withoutZone = #"^\s*(resets?\s+.{1,40}?)(?=\s+(?:what|current|esc|usage|approximate)\b|$)"#
        for pattern in [withZone, withoutZone] {
            if let found = TextParsing.extractFirst(pattern: pattern, text: tail),
               !found.lowercased().contains("current") {
                return found
            }
        }
        return nil
    }

    /// "Sonnet only" -> "Sonnet", "fable" -> "Fable".
    private static func modelLabel(_ scope: String) -> String {
        let name = scope.replacingOccurrences(of: #"(?i)\s+only$"#, with: "", options: .regularExpression)
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    private static func extractUsageError(text: String) -> String? {
        let lower = text.lowercased()

        if lower.contains("do you trust the files in this folder?"), !lower.contains("current session") {
            return "Claude CLI is waiting for a folder trust prompt. Run `claude` once and choose 'Yes, proceed', then retry."
        }
        if lower.contains("token_expired") || lower.contains("token has expired") {
            return "Claude CLI token expired. Run `claude login` to refresh."
        }
        if lower.contains("authentication_error") {
            return "Claude CLI authentication error. Run `claude login`."
        }
        if lower.contains("failed to load usage data") {
            return "Claude CLI could not load usage data. Open the CLI and retry `/usage`."
        }
        return nil
    }

    private static func extractIdentity(usageText: String, statusText: String?) -> ProviderIdentity? {
        let emailPatterns = [
            #"(?i)Account:\s+([^\s@]+@[^\s@]+)"#,
            #"(?i)Email:\s+([^\s@]+@[^\s@]+)"#,
            #"(?i)[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
        ]

        var email: String?
        for pattern in emailPatterns {
            if let found = TextParsing.extractFirst(pattern: pattern, text: usageText) {
                email = found
                break
            }
            if let status = statusText, let found = TextParsing.extractFirst(pattern: pattern, text: status) {
                email = found
                break
            }
        }

        let orgPatterns = [
            #"(?i)Org:\s*(.+)"#,
            #"(?i)Organization:\s*(.+)"#,
        ]
        var org: String?
        for pattern in orgPatterns {
            if let found = TextParsing.extractFirst(pattern: pattern, text: usageText) {
                org = found
                break
            }
            if let status = statusText, let found = TextParsing.extractFirst(pattern: pattern, text: status) {
                org = found
                break
            }
        }

        // Suppress org if it's just the email prefix
        if let email, let organization = org?.trimmingCharacters(in: .whitespacesAndNewlines),
           organization.lowercased().hasPrefix(email.lowercased()) {
            org = nil
        }

        let login = extractLoginMethod(text: statusText ?? "") ?? extractLoginMethod(text: usageText)

        guard email != nil || org != nil || login != nil else { return nil }

        return ProviderIdentity(
            email: email,
            organization: org,
            plan: login,
            authMethod: "cli"
        )
    }

    private static func extractLoginMethod(text: String) -> String? {
        guard !text.isEmpty else { return nil }

        if let explicit = TextParsing.extractFirst(pattern: #"(?i)login\s+method:\s*(.+)"#, text: text) {
            return cleanPlan(explicit)
        }

        // Only real plan names: a loose "Claude <word>" match picks up things
        // like "Claude Browser 3%" from the usage breakdown.
        if let plan = TextParsing.extractFirst(
            pattern: #"\b(claude\s+(?:pro|max(?:\s*\d+x)?|team|enterprise|free))\b"#,
            text: text
        ) {
            return cleanPlan(plan)
        }
        return nil
    }

    private static func cleanPlan(_ text: String) -> String {
        var cleaned = TextParsing.stripANSICodes(text)
        // Remove stray bracketed codes
        let pattern = #"\[\d+m"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
            cleaned = regex.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(cleaned.startIndex..., in: cleaned),
                withTemplate: ""
            )
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Date Parsing

    private static func parseResetDate(from text: String?) -> Date? {
        guard let raw = normalizeResetInput(text) else { return nil }
        let (cleanText, timeZone) = raw

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone ?? TimeZone.current
        formatter.defaultDate = Date()

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = formatter.timeZone

        // Try datetime formats
        let dateTimeFormats = [
            "MMM d, h:mma", "MMM d, h:mm a", "MMM d h:mma", "MMM d h:mm a",
            "MMM d, HH:mm", "MMM d HH:mm", "MMM d, ha", "MMM d, h a", "MMM d ha", "MMM d h a"
        ]
        for format in dateTimeFormats {
            formatter.dateFormat = format
            if let date = formatter.date(from: cleanText) {
                var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
                comps.second = 0
                guard let resolved = calendar.date(from: comps) else { return nil }
                // "Jan 2" read in late December is next year.
                if resolved < Date().addingTimeInterval(-86_400) {
                    return calendar.date(byAdding: .year, value: 1, to: resolved)
                }
                return resolved
            }
        }

        // Try time-only formats
        let timeFormats = ["h:mma", "h:mm a", "HH:mm", "H:mm", "ha", "h a"]
        for format in timeFormats {
            formatter.dateFormat = format
            if let time = formatter.date(from: cleanText) {
                let comps = calendar.dateComponents([.hour, .minute], from: time)
                guard let anchored = calendar.date(
                    bySettingHour: comps.hour ?? 0,
                    minute: comps.minute ?? 0,
                    second: 0,
                    of: Date()
                ) else { continue }
                if anchored >= Date() { return anchored }
                return calendar.date(byAdding: .day, value: 1, to: anchored)
            }
        }

        return nil
    }

    private static func normalizeResetInput(_ text: String?) -> (String, TimeZone?)? {
        guard var raw = text?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        raw = raw.replacingOccurrences(of: #"(?i)^resets?:?\s*"#, with: "", options: .regularExpression)
        raw = raw.replacingOccurrences(of: " at ", with: " ", options: .caseInsensitive)
        raw = raw.replacingOccurrences(of: #"(?<=\d)\.(\d{2})\b"#, with: ":$1", options: .regularExpression)

        var timeZone: TimeZone?
        if let tzRange = raw.range(of: #"\(([^)]+)\)"#, options: .regularExpression) {
            let tzID = String(raw[tzRange]).trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            raw.removeSubrange(tzRange)
            raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            timeZone = TimeZone(identifier: tzID)
        }

        raw = raw.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? nil : (raw, timeZone)
    }
}
