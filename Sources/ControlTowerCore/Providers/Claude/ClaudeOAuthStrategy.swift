import Foundation
#if os(macOS)
import Security
#endif

/// Fetch Claude usage via OAuth API using Claude CLI's stored credentials.
/// This is more reliable than PTY scraping as it uses direct API calls.
public struct ClaudeOAuthStrategy: ProviderFetchStrategy, Sendable {
    public let id = "claude-oauth"
    public let kind = ProviderFetchKind.oauth

    private static let usageURL = "https://api.anthropic.com/api/oauth/usage"
    private static let betaHeader = "oauth-2025-04-20"
    private static let credentialsPath = ".claude/.credentials.json"
    private static let keychainService = "Claude Code-credentials"

    public init() {}

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        // Cheap checks only: never read the secret here, or every refresh
        // would read the keychain twice (once here, once in fetch).
        if Self.cache.validCredentials() != nil { return true }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(Self.credentialsPath)
        if FileManager.default.fileExists(atPath: file.path) { return true }
        return KeychainAccess.itemExists(service: Self.keychainService)
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let credentials = try Self.loadCredentials(allowUI: context.allowsInteraction)

        // Claude Code refreshes its own token whenever it runs; until then the
        // stored one is stale and the CLI strategy takes over.
        if credentials.isExpired {
            throw ProviderFetchError.authenticationRequired(
                .claude,
                message: "Claude's sign-in token has expired. Open Claude Code once to renew it."
            )
        }

        let usage: OAuthUsageResponse
        do {
            usage = try await Self.fetchUsage(accessToken: credentials.accessToken)
        } catch ProviderFetchError.invalidCredentials(let provider) {
            Self.cache.clear()
            throw ProviderFetchError.invalidCredentials(provider)
        }

        let snapshot = Self.buildSnapshot(usage: usage)
        return makeResult(usage: snapshot, sourceLabel: "oauth")
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        // Fall back to CLI/Web on any error
        return true
    }

    // MARK: - Credential Loading

    private struct OAuthCredentials: Sendable {
        let accessToken: String
        let refreshToken: String?
        let expiresAt: Date?

        var isExpired: Bool {
            guard let expiresAt else { return true }
            return Date() >= expiresAt
        }
    }

    /// Keeps the token in memory until it expires, so the keychain is read
    /// at most once per token instead of on every refresh.
    private final class CredentialCache: @unchecked Sendable {
        private let lock = NSLock()
        private var credentials: OAuthCredentials?

        func validCredentials() -> OAuthCredentials? {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard let credentials, !credentials.isExpired else { return nil }
            return credentials
        }

        func store(_ credentials: OAuthCredentials) {
            self.lock.lock()
            self.credentials = credentials
            self.lock.unlock()
        }

        func clear() {
            self.lock.lock()
            self.credentials = nil
            self.lock.unlock()
        }
    }

    private static let cache = CredentialCache()

    private static func loadCredentials(allowUI: Bool) throws -> OAuthCredentials {
        if let cached = cache.validCredentials() {
            return cached
        }

        // The credentials file needs no permission (Linux, older installs).
        if let creds = try? loadFromFile() {
            cache.store(creds)
            return creds
        }

        #if os(macOS)
        let creds = try loadFromKeychain(allowUI: allowUI)
        cache.store(creds)
        return creds
        #else
        throw ProviderFetchError.authenticationRequired(.claude)
        #endif
    }

    private static func loadFromFile() throws -> OAuthCredentials {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let url = home.appendingPathComponent(credentialsPath)

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ProviderFetchError.authenticationRequired(.claude)
        }

        let data = try Data(contentsOf: url)
        return try parseCredentials(data)
    }

    #if os(macOS)
    private static func loadFromKeychain(allowUI: Bool) throws -> OAuthCredentials {
        switch KeychainAccess.readGenericPassword(service: keychainService, allowUI: allowUI) {
        case let .success(data):
            return try parseCredentials(data)
        case .needsUserApproval:
            throw ProviderFetchError.keychainApprovalNeeded(.claude, item: keychainService)
        case .denied:
            throw ProviderFetchError.authenticationRequired(
                .claude,
                message: "Keychain access was declined. Click Refresh to allow it, or Control Tower will use the Claude CLI."
            )
        case .notFound, .failed:
            throw ProviderFetchError.authenticationRequired(
                .claude,
                message: "Claude Code is not signed in. Run `claude` and log in."
            )
        }
    }
    #endif

    private static func parseCredentials(_ data: Data) throws -> OAuthCredentials {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let accessToken = oauth["accessToken"] as? String,
              !accessToken.isEmpty else {
            throw ProviderFetchError.parseError("Invalid credentials format")
        }

        let refreshToken = oauth["refreshToken"] as? String
        let expiresAt: Date? = {
            if let millis = oauth["expiresAt"] as? Double {
                return Date(timeIntervalSince1970: millis / 1000.0)
            }
            return nil
        }()

        return OAuthCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt
        )
    }

    // MARK: - API Calls

    private static func fetchUsage(accessToken: String) async throws -> OAuthUsageResponse {
        guard let url = URL(string: usageURL) else {
            throw ProviderFetchError.networkError("Invalid URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("ControlTower", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError("Invalid response")
        }

        switch http.statusCode {
        case 200:
            return try JSONDecoder().decode(OAuthUsageResponse.self, from: data)
        case 401:
            throw ProviderFetchError.invalidCredentials(.claude)
        default:
            let body = String(data: data, encoding: .utf8) ?? ""
            throw ProviderFetchError.networkError("HTTP \(http.statusCode): \(body.prefix(200))")
        }
    }

    // MARK: - Response Parsing

    /// Decodes an `/api/oauth/usage` body into a snapshot (internal for tests).
    static func snapshot(fromUsageJSON data: Data) throws -> UsageSnapshot {
        buildSnapshot(usage: try JSONDecoder().decode(OAuthUsageResponse.self, from: data))
    }

    private static func buildSnapshot(usage: OAuthUsageResponse) -> UsageSnapshot {
        // Parse 5-hour session window
        // Note: API returns utilization as percentage (0-100), not decimal
        let primary = usage.fiveHour.map { window in
            RateWindow(
                usedPercent: window.utilization ?? 0,
                windowMinutes: 5 * 60,
                resetsAt: parseISO8601Date(window.resetsAt),
                label: "Session"
            )
        }

        // Parse 7-day all models window
        let secondary = usage.sevenDay.map { window in
            RateWindow(
                usedPercent: window.utilization ?? 0,
                windowMinutes: 7 * 24 * 60,
                resetsAt: parseISO8601Date(window.resetsAt),
                label: "Weekly"
            )
        }

        // Model-specific weekly window: Sonnet or Opus, else whichever other
        // `seven_day_<model>` window the API reports, the fullest first.
        let otherModel = usage.otherModelWindows.max { ($0.window.utilization ?? 0) < ($1.window.utilization ?? 0) }
        let modelWindow = usage.sevenDaySonnet ?? usage.sevenDayOpus ?? otherModel?.window
        let modelLabel = usage.sevenDaySonnet != nil ? "Sonnet"
            : usage.sevenDayOpus != nil ? "Opus"
            : otherModel.map { $0.model.prefix(1).uppercased() + $0.model.dropFirst() } ?? "Model"
        let tertiary = modelWindow.map { window in
            RateWindow(
                usedPercent: window.utilization ?? 0,
                windowMinutes: 7 * 24 * 60,
                resetsAt: parseISO8601Date(window.resetsAt),
                label: modelLabel
            )
        }

        // Parse extra usage/cost
        var cost: ProviderCostInfo?
        if let extra = usage.extraUsage, extra.isEnabled == true {
            let usedCents = extra.usedCredits ?? 0
            let limitCents = extra.monthlyLimit ?? 0
            cost = ProviderCostInfo(
                monthlyCostUSD: usedCents / 100.0,
                remainingCredits: (limitCents - usedCents) / 100.0,
                totalCredits: limitCents / 100.0,
                currencyCode: extra.currency ?? "USD",
                period: "Monthly"
            )
        }

        return UsageSnapshot(
            providerID: .claude,
            primary: primary,
            secondary: secondary,
            tertiary: tertiary,
            cost: cost,
            updatedAt: Date()
        )
    }

    private static func parseISO8601Date(_ string: String?) -> Date? {
        guard let string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}

// MARK: - Response Models

private struct OAuthUsageResponse: Decodable {
    let fiveHour: OAuthUsageWindow?
    let sevenDay: OAuthUsageWindow?
    let sevenDayOAuthApps: OAuthUsageWindow?
    let sevenDayOpus: OAuthUsageWindow?
    let sevenDaySonnet: OAuthUsageWindow?
    let iguanaNecktie: OAuthUsageWindow?
    let extraUsage: OAuthExtraUsage?
    /// Weekly windows for models without a dedicated field (`seven_day_<model>`).
    let otherModelWindows: [(model: String, window: OAuthUsageWindow)]

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour"
        case sevenDay = "seven_day"
        case sevenDayOAuthApps = "seven_day_oauth_apps"
        case sevenDayOpus = "seven_day_opus"
        case sevenDaySonnet = "seven_day_sonnet"
        case iguanaNecktie = "iguana_necktie"
        case extraUsage = "extra_usage"
    }

    // Decode every field on its own: this endpoint is undocumented and adds or
    // reshapes fields, and one unexpected field must not hide all the others.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.fiveHour = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .fiveHour)
        self.sevenDay = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .sevenDay)
        self.sevenDayOAuthApps = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .sevenDayOAuthApps)
        self.sevenDayOpus = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .sevenDayOpus)
        self.sevenDaySonnet = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .sevenDaySonnet)
        self.iguanaNecktie = try? c.decodeIfPresent(OAuthUsageWindow.self, forKey: .iguanaNecktie)
        self.extraUsage = try? c.decodeIfPresent(OAuthExtraUsage.self, forKey: .extraUsage)

        let known: Set<String> = ["seven_day", "seven_day_oauth_apps", "seven_day_opus", "seven_day_sonnet"]
        let any = try decoder.container(keyedBy: AnyKey.self)
        self.otherModelWindows = any.allKeys
            .filter { $0.stringValue.hasPrefix("seven_day_") && !known.contains($0.stringValue) }
            .sorted { $0.stringValue < $1.stringValue }
            .compactMap { key in
                guard let window = try? any.decodeIfPresent(OAuthUsageWindow.self, forKey: key),
                      window.utilization != nil else { return nil }
                return (String(key.stringValue.dropFirst("seven_day_".count)), window)
            }
    }

    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
}

private struct OAuthUsageWindow: Decodable {
    let utilization: Double?
    let resetsAt: String?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetsAt = "resets_at"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try? c.decodeIfPresent(Double.self, forKey: .utilization) {
            self.utilization = value
        } else if let text = try? c.decodeIfPresent(String.self, forKey: .utilization) {
            self.utilization = Double(text)
        } else {
            self.utilization = nil
        }
        self.resetsAt = try? c.decodeIfPresent(String.self, forKey: .resetsAt)
    }
}

private struct OAuthExtraUsage: Decodable {
    let isEnabled: Bool?
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
        case currency
    }
}
