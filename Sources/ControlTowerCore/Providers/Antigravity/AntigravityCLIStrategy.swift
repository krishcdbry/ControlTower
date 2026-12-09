import Foundation

/// Fetch Antigravity (Codeium/Windsurf) usage via local language server API.
public struct AntigravityCLIStrategy: ProviderFetchStrategy, Sendable {
    public let id = "antigravity-local"
    public let kind = ProviderFetchKind.cli

    // Process name can be language_server_macos, language_server_macos_arm, or language_server_macos_x64
    private static let processNamePrefix = "language_server_macos"
    private static let getUserStatusPath = "/exa.language_server_pb.LanguageServerService/GetUserStatus"
    private static let commandModelConfigPath = "/exa.language_server_pb.LanguageServerService/GetCommandModelConfigs"
    private static let unleashPath = "/exa.language_server_pb.LanguageServerService/GetUnleashData"

    /// Where Antigravity 2.x writes its discovery files; tests point it elsewhere.
    private let daemonDirectory: URL

    public init() {
        self.init(daemonDirectory: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/daemon", isDirectory: true))
    }

    init(daemonDirectory: URL) {
        self.daemonDirectory = daemonDirectory
    }

    public func isAvailable(_ context: ProviderFetchContext) async -> Bool {
        if Self.discoverDaemon(in: daemonDirectory) != nil { return true }
        // Older versions: look for the language server process.
        do {
            let env = ProcessInfo.processInfo.environment
            let result = try await CLIExecutor.run(
                executable: "/bin/ps",
                arguments: ["-ax", "-o", "command="],
                environment: env,
                timeout: 5
            )
            let lower = result.output.lowercased()
            return lower.contains(Self.processNamePrefix) && lower.contains("antigravity")
        } catch {
            return false
        }
    }

    public func fetch(_ context: ProviderFetchContext) async throws -> ProviderFetchResult {
        let context: RequestContext
        if let discovered = Self.discoverDaemon(in: daemonDirectory) {
            context = discovered
        } else {
            // Older versions put the token and ports on the command line.
            let processInfo = try await Self.detectProcessInfo()
            let ports = try await Self.listeningPorts(pid: processInfo.pid)
            let working = try await Self.findWorkingEndpoint(ports: ports, csrfToken: processInfo.csrfToken)
            context = RequestContext(
                endpoints: Self.legacyEndpoints(working: working, extensionPort: processInfo.extensionPort),
                csrfToken: processInfo.csrfToken
            )
        }

        // Try GetUserStatus first, fall back to GetCommandModelConfigs
        do {
            let response = try await Self.makeRequest(
                path: Self.getUserStatusPath,
                body: Self.defaultRequestBody(),
                context: context
            )
            let snapshot = try Self.parseUserStatusResponse(response)
            return makeResult(usage: snapshot, sourceLabel: "local")
        } catch {
            let response = try await Self.makeRequest(
                path: Self.commandModelConfigPath,
                body: Self.defaultRequestBody(),
                context: context
            )
            let snapshot = try Self.parseCommandModelResponse(response)
            return makeResult(usage: snapshot, sourceLabel: "local")
        }
    }

    public func shouldFallback(on error: Error, context: ProviderFetchContext) -> Bool {
        false
    }

    // MARK: - Discovery File

    private struct DaemonInfo: Decodable {
        let pid: Int
        let httpsPort: Int?
        let httpPort: Int?
        let csrfToken: String
    }

    /// Antigravity 2.x runs `Antigravity.app/Contents/Resources/bin/language_server`
    /// and no longer puts its CSRF token on the command line. It writes the
    /// token and ports to `~/.gemini/antigravity/daemon/hub_<port>.json` instead.
    private static func discoverDaemon(in dir: URL) -> RequestContext? {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return nil }

        let newestFirst = files
            .filter { $0.pathExtension == "json" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
        for file in newestFirst {
            guard let data = try? Data(contentsOf: file),
                  let context = daemonContext(from: data, isRunning: isProcessRunning) else { continue }
            return context
        }
        return nil
    }

    static func daemonContext(from data: Data, isRunning: (Int) -> Bool) -> RequestContext? {
        guard let info = try? JSONDecoder().decode(DaemonInfo.self, from: data),
              !info.csrfToken.isEmpty else { return nil }
        let endpoints = daemonEndpoints(httpsPort: info.httpsPort, httpPort: info.httpPort)
        // Skip files left behind by a server that has exited.
        guard !endpoints.isEmpty, isRunning(info.pid) else { return nil }
        return RequestContext(endpoints: endpoints, csrfToken: info.csrfToken)
    }

    /// The server answers https only on httpsPort and plain http only on
    /// httpPort, so each port keeps its own scheme.
    static func daemonEndpoints(httpsPort: Int?, httpPort: Int?) -> [Endpoint] {
        var endpoints: [Endpoint] = []
        if let httpsPort { endpoints.append(Endpoint(scheme: .https, port: httpsPort)) }
        if let httpPort { endpoints.append(Endpoint(scheme: .http, port: httpPort)) }
        return endpoints
    }

    private static func isProcessRunning(_ pid: Int) -> Bool {
        kill(pid_t(pid), 0) == 0 || errno == EPERM
    }

    // MARK: - Process Detection

    private struct ProcessInfoResult: Sendable {
        let pid: Int
        let extensionPort: Int?
        let csrfToken: String
    }

    public static func isRunning() async -> Bool {
        (try? await detectProcessInfo()) != nil
    }

    private static func detectProcessInfo() async throws -> ProcessInfoResult {
        let env = ProcessInfo.processInfo.environment
        let result = try await CLIExecutor.run(
            executable: "/bin/ps",
            arguments: ["-ax", "-o", "pid=,command="],
            environment: env,
            timeout: 8
        )

        let lines = result.output.split(separator: "\n")
        var sawAntigravity = false

        for line in lines {
            let text = String(line)
            guard let match = matchProcessLine(text) else { continue }
            let lower = match.command.lowercased()
            guard lower.contains(processNamePrefix) else { continue }
            guard isAntigravityCommandLine(lower) else { continue }
            sawAntigravity = true
            guard let token = extractFlag("--csrf_token", from: match.command) else { continue }
            let port = extractPort("--extension_server_port", from: match.command)
            return ProcessInfoResult(pid: match.pid, extensionPort: port, csrfToken: token)
        }

        if sawAntigravity {
            throw AntigravityError.missingCSRFToken
        }
        throw AntigravityError.notRunning
    }

    private struct ProcessLineMatch {
        let pid: Int
        let command: String
    }

    private static func matchProcessLine(_ line: String) -> ProcessLineMatch? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, let pid = Int(parts[0]) else { return nil }
        return ProcessLineMatch(pid: pid, command: String(parts[1]))
    }

    private static func isAntigravityCommandLine(_ command: String) -> Bool {
        if command.contains("--app_data_dir") && command.contains("antigravity") { return true }
        if command.contains("/antigravity/") || command.contains("\\antigravity\\") { return true }
        return false
    }

    private static func extractFlag(_ flag: String, from command: String) -> String? {
        let pattern = "\(NSRegularExpression.escapedPattern(for: flag))[=\\s]+([^\\s]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        let range = NSRange(command.startIndex..<command.endIndex, in: command)
        guard let match = regex.firstMatch(in: command, options: [], range: range),
              let tokenRange = Range(match.range(at: 1), in: command) else { return nil }
        return String(command[tokenRange])
    }

    private static func extractPort(_ flag: String, from command: String) -> Int? {
        guard let raw = extractFlag(flag, from: command) else { return nil }
        return Int(raw)
    }

    // MARK: - Port Detection

    private static func listeningPorts(pid: Int) async throws -> [Int] {
        let lsofPaths = ["/usr/sbin/lsof", "/usr/bin/lsof"]
        guard let lsof = lsofPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw AntigravityError.portDetectionFailed("lsof not available")
        }

        let env = ProcessInfo.processInfo.environment
        let result = try await CLIExecutor.run(
            executable: lsof,
            arguments: ["-nP", "-iTCP", "-sTCP:LISTEN", "-a", "-p", String(pid)],
            environment: env,
            timeout: 8
        )

        let ports = parseListeningPorts(result.output)
        if ports.isEmpty {
            throw AntigravityError.portDetectionFailed("no listening ports found")
        }
        return ports
    }

    private static func parseListeningPorts(_ output: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #":(\d+)\s+\(LISTEN\)"#) else { return [] }
        let range = NSRange(output.startIndex..<output.endIndex, in: output)
        var ports: Set<Int> = []
        regex.enumerateMatches(in: output, options: [], range: range) { match, _, _ in
            guard let match,
                  let range = Range(match.range(at: 1), in: output),
                  let value = Int(output[range]) else { return }
            ports.insert(value)
        }
        return ports.sorted()
    }

    /// Tries every listening port with https, then http, using GetUserStatus,
    /// and returns the port together with the scheme it answered on.
    private static func findWorkingEndpoint(ports: [Int], csrfToken: String) async throws -> Endpoint {
        let candidates = probeEndpoints(ports: ports)
        do {
            return try await firstAnswer(from: candidates) { endpoint in
                try await sendRequest(to: endpoint, path: getUserStatusPath, body: defaultRequestBody(), csrfToken: csrfToken)
            }.endpoint
        } catch {
            throw AntigravityError.portDetectionFailed("no working API port found")
        }
    }

    static func probeEndpoints(ports: [Int]) -> [Endpoint] {
        ports.flatMap { [Endpoint(scheme: .https, port: $0), Endpoint(scheme: .http, port: $0)] }
    }

    /// The endpoint that answered the probe, in the scheme it answered on,
    /// then the extension server port over plain http.
    static func legacyEndpoints(working: Endpoint, extensionPort: Int?) -> [Endpoint] {
        guard let extensionPort, extensionPort != working.port else { return [working] }
        return [working, Endpoint(scheme: .http, port: extensionPort)]
    }

    // MARK: - HTTP Requests

    struct Endpoint: Sendable, Equatable, CustomStringConvertible {
        enum Scheme: String, Sendable {
            case https, http
        }

        let scheme: Scheme
        let port: Int

        var description: String { "\(scheme.rawValue)://127.0.0.1:\(port)" }
    }

    struct RequestContext: Sendable {
        /// Tried in order until one answers.
        let endpoints: [Endpoint]
        let csrfToken: String
    }

    private static func defaultRequestBody() -> [String: Any] {
        [
            "metadata": [
                "ideName": "antigravity",
                "extensionName": "antigravity",
                "ideVersion": "unknown",
                "locale": "en",
            ]
        ]
    }

    private static func unleashRequestBody() -> [String: Any] {
        [
            "context": [
                "properties": [
                    "devMode": "false",
                    "extensionVersion": "unknown",
                    "hasAnthropicModelAccess": "true",
                    "ide": "antigravity",
                    "ideVersion": "unknown",
                    "installationId": "controltower",
                    "language": "UNSPECIFIED",
                    "os": "macos",
                    "requestedModelId": "MODEL_UNSPECIFIED",
                ]
            ]
        ]
    }

    private static func makeRequest(path: String, body: [String: Any], context: RequestContext) async throws -> Data {
        try await firstAnswer(from: context.endpoints) { endpoint in
            try await sendRequest(to: endpoint, path: path, body: body, csrfToken: context.csrfToken)
        }.data
    }

    /// Sends to each endpoint in order and returns the first answer, or the
    /// last endpoint's error when none answers.
    static func firstAnswer(
        from endpoints: [Endpoint],
        send: (Endpoint) async throws -> Data
    ) async throws -> (endpoint: Endpoint, data: Data) {
        var lastError: Error = AntigravityError.portDetectionFailed("no API port found")
        for endpoint in endpoints {
            do {
                return (endpoint, try await send(endpoint))
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private static func sendRequest(to endpoint: Endpoint, path: String, body: [String: Any], csrfToken: String) async throws -> Data {
        guard let url = URL(string: "\(endpoint)\(path)") else {
            throw AntigravityError.apiError("Invalid URL")
        }

        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = 8
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(String(bodyData.count), forHTTPHeaderField: "Content-Length")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue(csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config, delegate: InsecureSessionDelegate.shared, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AntigravityError.apiError("Invalid response")
        }
        guard http.statusCode == 200 else {
            throw AntigravityError.apiError("HTTP \(http.statusCode)")
        }
        return data
    }

    // MARK: - Response Parsing

    private static func parseUserStatusResponse(_ data: Data) throws -> UsageSnapshot {
        let decoder = JSONDecoder()
        let response = try decoder.decode(UserStatusResponse.self, from: data)

        if let code = response.code, !code.isOK {
            throw AntigravityError.apiError(code.rawValue)
        }

        guard let userStatus = response.userStatus else {
            throw AntigravityError.parseFailed("Missing userStatus")
        }

        let modelConfigs = userStatus.cascadeModelConfigData?.clientModelConfigs ?? []
        let models = modelConfigs.compactMap(quotaFromConfig)
        let email = userStatus.email
        let planName = userStatus.planStatus?.planInfo?.preferredName

        return buildSnapshot(models: models, email: email, plan: planName)
    }

    private static func parseCommandModelResponse(_ data: Data) throws -> UsageSnapshot {
        let decoder = JSONDecoder()
        let response = try decoder.decode(CommandModelConfigResponse.self, from: data)

        if let code = response.code, !code.isOK {
            throw AntigravityError.apiError(code.rawValue)
        }

        let modelConfigs = response.clientModelConfigs ?? []
        let models = modelConfigs.compactMap(quotaFromConfig)
        return buildSnapshot(models: models, email: nil, plan: nil)
    }

    private static func quotaFromConfig(_ config: ModelConfig) -> ModelQuota? {
        guard let quota = config.quotaInfo else { return nil }
        let reset = quota.resetTime.flatMap(parseDate)
        return ModelQuota(
            label: config.label,
            modelId: config.modelOrAlias.model,
            remainingFraction: quota.remainingFraction,
            resetTime: reset
        )
    }

    static func buildSnapshot(models: [ModelQuota], email: String?, plan: String?) -> UsageSnapshot {
        let ordered = selectModels(models)

        // No model quotas means nothing was measured: no window, not 0%.
        let primary = ordered.first.map { quota in
            RateWindow(
                usedPercent: 100 - quota.remainingPercent,
                resetsAt: quota.resetTime,
                label: quota.label
            )
        }

        let secondary = ordered.count > 1 ? RateWindow(
            usedPercent: 100 - ordered[1].remainingPercent,
            resetsAt: ordered[1].resetTime,
            label: ordered[1].label
        ) : nil

        let tertiary = ordered.count > 2 ? RateWindow(
            usedPercent: 100 - ordered[2].remainingPercent,
            resetsAt: ordered[2].resetTime,
            label: ordered[2].label
        ) : nil

        return UsageSnapshot(
            providerID: .antigravity,
            primary: primary,
            secondary: secondary,
            tertiary: tertiary,
            updatedAt: Date(),
            identity: ProviderIdentity(email: email, plan: plan, authMethod: "local")
        )
    }

    /// One entry per model family ("Gemini 4 Neon (High)" -> "Gemini 4 Neon"),
    /// using the fullest variant, fullest family first. On ties, the first
    /// family of each vendor (Claude, Gemini, ...) comes before the rest, so the
    /// menu shows a mix rather than three variants of one vendor.
    static func selectModels(_ models: [ModelQuota]) -> [ModelQuota] {
        var families: [(name: String, quota: ModelQuota, order: Int)] = []
        for (index, model) in models.enumerated() {
            let name = model.label
                .replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "", options: .regularExpression)
            if let i = families.firstIndex(where: { $0.name == name }) {
                if model.remainingPercent < families[i].quota.remainingPercent {
                    families[i].quota = model
                }
            } else {
                families.append((name, model, index))
            }
        }

        // "Orchestrator" entries route requests internally; show them only if
        // nothing else has a quota.
        let visible = families.filter { !$0.name.lowercased().hasPrefix("orchestrator") }
        let pool = visible.isEmpty ? families : visible

        var seenVendors = Set<String>()
        let ranked = pool.map { family -> (name: String, quota: ModelQuota, order: Int, firstOfVendor: Bool) in
            let vendor = family.name.split(separator: " ").first.map { $0.lowercased() } ?? family.name
            return (family.name, family.quota, family.order, seenVendors.insert(vendor).inserted)
        }

        return ranked
            .sorted { a, b in
                if a.quota.remainingPercent != b.quota.remainingPercent {
                    return a.quota.remainingPercent < b.quota.remainingPercent
                }
                if a.firstOfVendor != b.firstOfVendor { return a.firstOfVendor }
                return a.order < b.order
            }
            .map { ModelQuota(label: $0.name, modelId: $0.quota.modelId, remainingFraction: $0.quota.remainingFraction, resetTime: $0.quota.resetTime) }
    }

    private static func parseDate(_ value: String) -> Date? {
        if let date = ISO8601DateFormatter().date(from: value) {
            return date
        }
        if let seconds = Double(value) {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }
}

// MARK: - Model Quota

struct ModelQuota: Sendable {
    let label: String
    let modelId: String
    let remainingFraction: Double?
    let resetTime: Date?

    var remainingPercent: Double {
        guard let remainingFraction else { return 0 }
        return max(0, min(100, remainingFraction * 100))
    }
}

// MARK: - Errors

public enum AntigravityError: LocalizedError, Sendable {
    case notRunning
    case missingCSRFToken
    case portDetectionFailed(String)
    case apiError(String)
    case parseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notRunning:
            return "Antigravity not detected. Launch Antigravity and retry."
        case .missingCSRFToken:
            return "Antigravity CSRF token not found. Restart the app and retry."
        case .portDetectionFailed(let message):
            return "Port detection failed: \(message)"
        case .apiError(let message):
            return "API error: \(message)"
        case .parseFailed(let message):
            return "Parse failed: \(message)"
        }
    }
}

// MARK: - Response Types

private struct UserStatusResponse: Decodable {
    let code: CodeValue?
    let message: String?
    let userStatus: UserStatus?
}

private struct CommandModelConfigResponse: Decodable {
    let code: CodeValue?
    let message: String?
    let clientModelConfigs: [ModelConfig]?
}

private struct UserStatus: Decodable {
    let email: String?
    let planStatus: PlanStatus?
    let cascadeModelConfigData: ModelConfigData?
}

private struct PlanStatus: Decodable {
    let planInfo: PlanInfo?
}

private struct PlanInfo: Decodable {
    let planName: String?
    let planDisplayName: String?
    let displayName: String?
    let productName: String?
    let planShortName: String?

    var preferredName: String? {
        [planDisplayName, displayName, productName, planName, planShortName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }
}

private struct ModelConfigData: Decodable {
    let clientModelConfigs: [ModelConfig]?
}

private struct ModelConfig: Decodable {
    let label: String
    let modelOrAlias: ModelAlias
    let quotaInfo: QuotaInfo?
}

private struct ModelAlias: Decodable {
    let model: String
}

private struct QuotaInfo: Decodable {
    let remainingFraction: Double?
    let resetTime: String?
}

private enum CodeValue: Decodable {
    case int(Int)
    case string(String)

    var isOK: Bool {
        switch self {
        case .int(let value): return value == 0
        case .string(let value):
            let lower = value.lowercased()
            return lower == "ok" || lower == "success" || value == "0"
        }
    }

    var rawValue: String {
        switch self {
        case .int(let value): return "\(value)"
        case .string(let value): return value
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int.self) {
            self = .int(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported code type")
    }
}

// MARK: - Insecure Session Delegate

private final class InsecureSessionDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    static let shared = InsecureSessionDelegate()

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
