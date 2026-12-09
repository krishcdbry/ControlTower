import Foundation

/// Fetch Cursor usage via web API with cookies.
public struct CursorWebStrategy: ProviderFetchStrategy, Sendable {
    public let id = "cursor-web"
    public let kind = ProviderFetchKind.web

    private static let cookieClient = BrowserCookieClient()
    private static let sessionCookieNames: Set<String> = [
        "WorkosCursorSessionToken",
        "__Secure-next-auth.session-token",
        "next-auth.session-token",
    ]
    private static let cookieDomains = ["cursor.com", "cursor.sh"]

    public init() {}

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        guard context.settings?.cookieSource != .off else { return false }
        // Cheap check only. Reading cookies needs a browser's keychain key,
        // which happens in fetch, and only when a session cookie exists.
        if Self.sessionCache.get() != nil { return true }
        return Browser.defaultImportOrder.contains(where: BrowserCookieClient.hasCookieDatabase)
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let session = try Self.importSession(allowUI: context.allowsInteraction)
        do {
            return try await fetchUsage(cookieHeader: session.cookieHeader, sourceLabel: session.sourceLabel)
        } catch ProviderFetchError.invalidCredentials(let provider) {
            // Logged out or cookie rotated: look again next time.
            Self.sessionCache.clear()
            throw ProviderFetchError.invalidCredentials(provider)
        }
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        if case ProviderFetchError.authenticationRequired = error { return false }
        if case ProviderFetchError.invalidCredentials = error { return false }
        if case ProviderFetchError.keychainApprovalNeeded = error { return false }
        return true
    }

    // MARK: - Cookie Import

    private struct SessionInfo: Sendable {
        let cookies: [HTTPCookie]
        let sourceLabel: String

        var cookieHeader: String {
            cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        }
    }

    /// The imported session, kept in memory so the browser's cookie store and
    /// keychain key are not read again on every refresh.
    private final class SessionCache: @unchecked Sendable {
        private let lock = NSLock()
        private var session: SessionInfo?

        func get() -> SessionInfo? {
            self.lock.lock()
            defer { self.lock.unlock() }
            guard let session else { return nil }
            if session.cookies.contains(where: { ($0.expiresDate ?? .distantFuture) <= Date() }) {
                self.session = nil
                return nil
            }
            return session
        }

        func set(_ session: SessionInfo) {
            self.lock.lock()
            self.session = session
            self.lock.unlock()
        }

        func clear() {
            self.lock.lock()
            self.session = nil
            self.lock.unlock()
        }
    }

    private static let sessionCache = SessionCache()

    private static func importSession(allowUI: Bool) throws -> SessionInfo {
        if let cached = sessionCache.get() {
            return cached
        }

        // Only the session cookies are requested, so a browser's keychain key
        // is read only if that browser is actually signed in to Cursor.
        let query = BrowserCookieClient.CookieQuery(domains: cookieDomains, names: sessionCookieNames)
        var approvalNeeded: String?
        var accessProblem: String?

        for browser in Browser.defaultImportOrder where BrowserCookieClient.hasCookieDatabase(browser) {
            do {
                let sources = try cookieClient.records(matching: query, in: browser, allowUI: allowUI)
                for source in sources where !source.records.isEmpty {
                    let httpCookies = BrowserCookieClient.makeHTTPCookies(source.records, origin: query.origin)
                    if httpCookies.contains(where: { sessionCookieNames.contains($0.name) }) {
                        let session = SessionInfo(cookies: httpCookies, sourceLabel: source.label)
                        sessionCache.set(session)
                        return session
                    }
                }
            } catch CookieError.keychainApprovalNeeded(let service) {
                approvalNeeded = approvalNeeded ?? service
            } catch let CookieError.accessDenied(message) {
                accessProblem = accessProblem ?? message
            } catch {
                continue
            }
        }

        if let approvalNeeded {
            throw ProviderFetchError.keychainApprovalNeeded(.cursor, item: approvalNeeded)
        }
        if let accessProblem {
            throw ProviderFetchError.authenticationRequired(.cursor, message: accessProblem)
        }
        let browsers = Browser.defaultImportOrder.map(\.displayName).joined(separator: ", ")
        throw ProviderFetchError.authenticationRequired(
            .cursor,
            message: "No Cursor session found. Log in at cursor.com in \(browsers)."
        )
    }

    // MARK: - API Fetch

    private func fetchUsage(cookieHeader: String, sourceLabel: String) async throws -> ProviderFetchResult {
        // Fetch user info and usage summary in parallel
        async let userInfoTask = fetchUserInfo(cookieHeader: cookieHeader)
        async let usageSummaryTask = fetchUsageSummary(cookieHeader: cookieHeader)

        let userInfo = try await userInfoTask
        let usageSummary = try await usageSummaryTask

        return parseUsageSummary(usageSummary, userInfo: userInfo, sourceLabel: sourceLabel)
    }

    private struct UserInfo {
        let id: String?
        let email: String?
        let name: String?
        let sub: String?
    }

    private func fetchUserInfo(cookieHeader: String) async throws -> UserInfo {
        let url = URL(string: "https://www.cursor.com/api/auth/me")!

        let (data, response) = try await HTTPClient.get(
            url: url,
            headers: [
                "Cookie": cookieHeader,
                "Accept": "application/json",
                "User-Agent": "ControlTower/1.0"
            ]
        )

        guard response.statusCode == 200 else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw ProviderFetchError.invalidCredentials(.cursor)
            }
            return UserInfo(id: nil, email: nil, name: nil, sub: nil)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return UserInfo(id: nil, email: nil, name: nil, sub: nil)
        }

        return UserInfo(
            id: json["id"] as? String,
            email: json["email"] as? String,
            name: json["name"] as? String,
            sub: json["sub"] as? String
        )
    }

    /// Fetch from the NEW /api/usage-summary endpoint (credits-based plans)
    private func fetchUsageSummary(cookieHeader: String) async throws -> [String: Any] {
        let url = URL(string: "https://www.cursor.com/api/usage-summary")!

        let (data, response) = try await HTTPClient.get(
            url: url,
            headers: [
                "Cookie": cookieHeader,
                "Accept": "application/json",
                "User-Agent": "ControlTower/1.0"
            ]
        )

        guard response.statusCode == 200 else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw ProviderFetchError.invalidCredentials(.cursor)
            }
            throw HTTPError.httpError(response.statusCode, nil)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parseError("Invalid usage-summary response")
        }

        return json
    }

    private func parseUsageSummary(_ json: [String: Any], userInfo: UserInfo, sourceLabel: String) -> ProviderFetchResult {
        // Parse billing cycle end date
        var billingCycleEnd: Date? = nil
        if let endDateStr = json["billingCycleEnd"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            billingCycleEnd = formatter.date(from: endDateStr) ?? ISO8601DateFormatter().date(from: endDateStr)
        }

        // Parse plan usage (credits-based)
        var planUsedCents = 0
        var planLimitCents = 0
        var planPercentUsed: Double = 0

        if let individual = json["individualUsage"] as? [String: Any],
           let plan = individual["plan"] as? [String: Any] {
            planUsedCents = plan["used"] as? Int ?? 0
            planLimitCents = plan["limit"] as? Int ?? 0

            // Calculate percent used from raw values
            if planLimitCents > 0 {
                planPercentUsed = (Double(planUsedCents) / Double(planLimitCents)) * 100
            } else if let totalPercent = plan["totalPercentUsed"] as? Double {
                // Normalize: API might return 0-1 or 0-100
                planPercentUsed = totalPercent <= 1 ? totalPercent * 100 : totalPercent
            }
        }

        // Parse on-demand usage
        var onDemandUsedCents = 0
        var onDemandLimitCents: Int? = nil

        if let individual = json["individualUsage"] as? [String: Any],
           let onDemand = individual["onDemand"] as? [String: Any] {
            onDemandUsedCents = onDemand["used"] as? Int ?? 0
            onDemandLimitCents = onDemand["limit"] as? Int
        }

        let membershipType = json["membershipType"] as? String

        // Convert to dollars (only on-demand values are used for now)
        let onDemandUsedDollars = Double(onDemandUsedCents) / 100.0
        let onDemandLimitDollars = onDemandLimitCents.map { Double($0) / 100.0 }

        // Build primary rate window (plan usage)
        let primary = RateWindow(
            usedPercent: planPercentUsed,
            resetsAt: billingCycleEnd,
            label: "Plan"
        )

        // Build secondary rate window (on-demand credits) if applicable
        var secondary: RateWindow? = nil
        if onDemandUsedCents > 0 || onDemandLimitCents != nil {
            let onDemandPercent: Double
            if let limit = onDemandLimitDollars, limit > 0 {
                onDemandPercent = (onDemandUsedDollars / limit) * 100
            } else {
                onDemandPercent = 0
            }

            let creditsLabel: String
            if let limit = onDemandLimitDollars {
                creditsLabel = String(format: "$%.2f / $%.2f", onDemandUsedDollars, limit)
            } else {
                creditsLabel = String(format: "$%.2f used", onDemandUsedDollars)
            }

            secondary = RateWindow(
                usedPercent: onDemandPercent,
                resetsAt: billingCycleEnd,
                label: creditsLabel
            )
        }

        // Format plan name
        let planName: String?
        if let membership = membershipType {
            switch membership.lowercased() {
            case "free", "hobby":
                planName = "Cursor Free"
            case "pro":
                planName = "Cursor Pro"
            case "enterprise":
                planName = "Cursor Enterprise"
            case "team":
                planName = "Cursor Team"
            default:
                planName = "Cursor \(membership.capitalized)"
            }
        } else {
            planName = nil
        }

        let snapshot = UsageSnapshot(
            providerID: .cursor,
            primary: primary,
            secondary: secondary,
            updatedAt: Date(),
            identity: ProviderIdentity(
                email: userInfo.email,
                plan: planName,
                authMethod: "web"
            )
        )

        return makeResult(usage: snapshot, sourceLabel: sourceLabel)
    }
}
