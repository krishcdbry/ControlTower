import Foundation

/// Reads Copilot quotas from GitHub's `copilot_internal/user` endpoint, the one
/// Copilot's own editor extensions use. It reports the plan and monthly quotas
/// (premium requests, chat, completions) with how much of each is left.
///
/// Earlier versions never asked GitHub about Copilot and showed "Unlimited 0%"
/// for anyone signed in to the GitHub CLI, with or without Copilot.
enum CopilotQuota {
    static let path = "/copilot_internal/user"

    /// Builds a snapshot from the endpoint's JSON. Only limited quotas become
    /// usage windows; unlimited ones are not shown as a percentage.
    static func snapshot(from data: Data, email: String?, authMethod: String) throws -> UsageSnapshot {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parseError("Unexpected Copilot response")
        }

        let resetsAt = self.resetDate(json)
        let quotas = json["quota_snapshots"] as? [String: Any] ?? [:]
        let order: [(key: String, label: String)] = [
            ("premium_interactions", "Premium requests"),
            ("chat", "Chat"),
            ("completions", "Completions"),
        ]
        let windows: [RateWindow] = order.compactMap { item in
            guard let quota = quotas[item.key] as? [String: Any],
                  (quota["unlimited"] as? Bool) != true,
                  let entitlement = self.number(quota["entitlement"]), entitlement > 0 else { return nil }
            let used: Double
            if let percentLeft = self.number(quota["percent_remaining"]) {
                used = 100 - percentLeft
            } else if let remaining = self.number(quota["remaining"]) {
                used = (entitlement - remaining) / entitlement * 100
            } else {
                return nil
            }
            return RateWindow(
                usedPercent: used,
                usedMessages: self.number(quota["remaining"]).map { Int(entitlement - $0) },
                limitMessages: Int(entitlement),
                resetsAt: resetsAt,
                label: item.label
            )
        }

        return UsageSnapshot(
            providerID: .copilot,
            primary: windows.first,
            secondary: windows.dropFirst().first,
            tertiary: windows.dropFirst(2).first,
            updatedAt: Date(),
            identity: ProviderIdentity(
                email: email,
                plan: self.planName(sku: json["access_type_sku"] as? String, plan: json["copilot_plan"] as? String),
                authMethod: authMethod
            ),
            metadata: ["user": json["login"] as? String ?? ""]
        )
    }

    /// "free_limited_copilot" -> "Copilot Free", "copilot_pro_plus" -> "Copilot Pro+".
    static func planName(sku: String?, plan: String?) -> String? {
        let sku = sku?.lowercased() ?? ""
        let plan = plan?.lowercased() ?? ""
        if sku.contains("free") { return "Copilot Free" }
        if sku.contains("pro_plus") || sku.contains("pro+") { return "Copilot Pro+" }
        if plan == "business" || sku.contains("business") { return "Copilot Business" }
        if plan == "enterprise" || sku.contains("enterprise") { return "Copilot Enterprise" }
        if sku.contains("pro") || plan == "individual" { return "Copilot Pro" }
        return plan.isEmpty ? nil : "Copilot \(plan.capitalized)"
    }

    private static func resetDate(_ json: [String: Any]) -> Date? {
        if let text = json["quota_reset_date_utc"] as? String {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: text) { return date }
        }
        if let text = json["quota_reset_date"] as? String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.date(from: text)
        }
        return nil
    }

    private static func number(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }

    static let noAccessMessage = "This GitHub account has no Copilot access."
}

/// Fetch Copilot quotas through the GitHub CLI's login.
public struct CopilotCLIStrategy: ProviderFetchStrategy, Sendable {
    public let id = "copilot-cli"
    public let kind = ProviderFetchKind.cli

    public init() {}

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        guard CLIExecutor.findExecutable("gh") != nil else { return false }
        let result = try? await CLIExecutor.runTool("gh", arguments: ["auth", "status"], timeout: 10)
        return result?.isSuccess ?? false
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let quota = try await CLIExecutor.runTool("gh", arguments: ["api", CopilotQuota.path], timeout: 20)
        guard quota.isSuccess else {
            let message = quota.errorOutput + quota.output
            if message.contains("404") || message.contains("403") || message.localizedCaseInsensitiveContains("not found") {
                throw ProviderFetchError.authenticationRequired(.copilot, message: CopilotQuota.noAccessMessage)
            }
            throw ProviderFetchError.authenticationRequired(
                .copilot,
                message: "GitHub CLI could not read Copilot usage. Run `gh auth login`."
            )
        }

        // The email is optional; the account's plan and quotas come from above.
        var email: String?
        if let user = try? await CLIExecutor.runTool("gh", arguments: ["api", "user"], timeout: 10),
           user.isSuccess,
           let json = try? JSONSerialization.jsonObject(with: Data(user.output.utf8)) as? [String: Any] {
            email = json["email"] as? String
        }

        let snapshot = try CopilotQuota.snapshot(from: Data(quota.output.utf8), email: email, authMethod: "gh-cli")
        return makeResult(usage: snapshot, sourceLabel: "gh-cli")
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        if case ProviderFetchError.authenticationRequired = error { return false }
        if case ProviderFetchError.invalidCredentials = error { return false }
        return true
    }
}

/// Fetch Copilot quotas with a GitHub token from GITHUB_TOKEN or GH_TOKEN.
public struct CopilotAPIStrategy: ProviderFetchStrategy, Sendable {
    public let id = "copilot-api"
    public let kind = ProviderFetchKind.apiToken

    public init() {}

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        context.environment["GITHUB_TOKEN"] != nil || context.environment["GH_TOKEN"] != nil
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let token = context.environment["GITHUB_TOKEN"] ?? context.environment["GH_TOKEN"] ?? ""
        guard !token.isEmpty else {
            throw ProviderFetchError.authenticationRequired(.copilot)
        }

        let headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
            "X-GitHub-Api-Version": "2022-11-28",
        ]
        let (data, response) = try await HTTPClient.get(
            url: URL(string: "https://api.github.com\(CopilotQuota.path)")!,
            headers: headers
        )
        switch response.statusCode {
        case 200:
            break
        case 401:
            throw ProviderFetchError.invalidCredentials(.copilot)
        case 403, 404:
            throw ProviderFetchError.authenticationRequired(.copilot, message: CopilotQuota.noAccessMessage)
        default:
            throw ProviderFetchError.networkError("HTTP \(response.statusCode)")
        }

        var email: String?
        if let (userData, userResponse) = try? await HTTPClient.get(
            url: URL(string: "https://api.github.com/user")!,
            headers: headers
        ), userResponse.statusCode == 200,
           let json = try? JSONSerialization.jsonObject(with: userData) as? [String: Any] {
            email = json["email"] as? String
        }

        let snapshot = try CopilotQuota.snapshot(from: data, email: email, authMethod: "api-token")
        return makeResult(usage: snapshot, sourceLabel: "api")
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        true
    }
}
