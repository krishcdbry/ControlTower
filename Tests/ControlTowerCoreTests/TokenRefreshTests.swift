import Foundation
import Testing
@testable import ControlTowerCore

// MARK: - Helpers

private func jwt(expiresIn seconds: TimeInterval, extra: [String: Any] = [:]) -> String {
    func encode(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
    var claims = extra
    claims["exp"] = Int(Date().timeIntervalSince1970 + seconds)
    claims["jti"] = UUID().uuidString
    return encode(["alg": "none"]) + "." + encode(claims) + ".signature"
}

private func requestBody(_ request: URLRequest) -> String {
    if let body = request.httpBody { return String(decoding: body, as: UTF8.self) }
    guard let stream = request.httpBodyStream else { return "" }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        if read <= 0 { break }
        data.append(buffer, count: read)
    }
    return String(decoding: data, as: UTF8.self)
}

private func stubSession(_ protocolClass: AnyClass) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [protocolClass]
    return URLSession(configuration: configuration)
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func increment(_ key: String) { lock.withLock { counts[key, default: 0] += 1 } }
    func count(_ key: String) -> Int { lock.withLock { counts[key] ?? 0 } }
}

// MARK: - Codex

/// Answers the usage endpoint: 401 for expired or revoked tokens, usage otherwise.
private final class CodexRefreshStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let token = (request.value(forHTTPHeaderField: "Authorization") ?? "").replacingOccurrences(of: "Bearer ", with: "")
        let expiry = CodexLogin.expiry(ofJWT: token) ?? .distantPast
        let status = expiry < Date() || Self.claims(token).contains("revoked") ? 401 : 200
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"plan_type":"plus","rate_limit":{"primary_window":{"used_percent":30,"limit_window_seconds":18000}}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func claims(_ token: String) -> String {
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return "" }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        return String(decoding: Data(base64Encoded: payload) ?? Data(), as: UTF8.self)
    }
}

/// Stands in for Codex: optionally writes a renewed login, and counts calls.
private final class FakeCodexRefresher: CodexLoginRefreshing, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let renewedToken: String?

    init(renewedToken: String?) { self.renewedToken = renewedToken }

    var callCount: Int { lock.withLock { calls } }

    func refreshLogin(codexHome: URL, environment: [String: String]) async throws {
        lock.withLock { calls += 1 }
        guard let renewedToken else { return }
        let auth = #"{"auth_mode":"chatgpt","tokens":{"access_token":"\#(renewedToken)","refresh_token":"rotated","account_id":"acct"}}"#
        try Data(auth.utf8).write(to: codexHome.appendingPathComponent("auth.json"))
    }
}

private struct CodexHome {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-refresh-\(UUID().uuidString)")
    var environment: [String: String] { ["CODEX_HOME": root.path] }

    init(accessToken: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let auth = #"{"auth_mode":"chatgpt","tokens":{"access_token":"\#(accessToken)","refresh_token":"original","account_id":"acct"}}"#
        try Data(auth.utf8).write(to: root.appendingPathComponent("auth.json"))
    }

    func accessToken() throws -> String? {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("auth.json"))) as? [String: Any]
        return (json?["tokens"] as? [String: Any])?["access_token"] as? String
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Codex login refresh")
struct CodexLoginRefreshTests {
    @Test("An expired login is renewed through Codex before usage is requested")
    func expiredLogin() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: -60))
        defer { home.remove() }
        let session = stubSession(CodexRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let refresher = FakeCodexRefresher(renewedToken: jwt(expiresIn: 864_000))
        let strategy = CodexCLIStrategy(session: session, refresher: refresher, refreshGate: CodexLoginRefreshGate())

        let result = try await strategy.fetch(ProviderFetchContext(runtime: .app, environment: home.environment))
        #expect(result.usage.primary?.usedPercent == 30)
        #expect(refresher.callCount == 1)
    }

    @Test("A token the server rejects is renewed once and the request retried")
    func rejectedToken() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: 864_000, extra: ["revoked": true]))
        defer { home.remove() }
        let session = stubSession(CodexRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let refresher = FakeCodexRefresher(renewedToken: jwt(expiresIn: 864_000))
        let strategy = CodexCLIStrategy(session: session, refresher: refresher, refreshGate: CodexLoginRefreshGate())

        let result = try await strategy.fetch(ProviderFetchContext(runtime: .app, environment: home.environment))
        #expect(result.usage.identity?.plan == "Plus")
        #expect(refresher.callCount == 1)
    }

    @Test("A valid login is used as is")
    func validLogin() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: 864_000))
        defer { home.remove() }
        let session = stubSession(CodexRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let refresher = FakeCodexRefresher(renewedToken: jwt(expiresIn: 864_000))
        let strategy = CodexCLIStrategy(session: session, refresher: refresher, refreshGate: CodexLoginRefreshGate())

        _ = try await strategy.fetch(ProviderFetchContext(runtime: .app, environment: home.environment))
        #expect(refresher.callCount == 0)
    }

    @Test("When Codex cannot renew the login it says so, and waits before trying again")
    func signedOut() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: -60))
        defer { home.remove() }
        let session = stubSession(CodexRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let refresher = FakeCodexRefresher(renewedToken: nil)
        let strategy = CodexCLIStrategy(session: session, refresher: refresher, refreshGate: CodexLoginRefreshGate())
        let context = ProviderFetchContext(runtime: .app, environment: home.environment)

        for _ in 0..<2 {
            do {
                _ = try await strategy.fetch(context)
                Issue.record("Expected a sign-in error")
            } catch ProviderFetchError.authenticationRequired(.codex, let message) {
                #expect(message == CodexLogin.signInAgain)
            }
        }
        #expect(refresher.callCount == 1)
    }

    @Test("The app-server conversation renews auth.json")
    func appServerConversation() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: -60))
        defer { home.remove() }
        let script = home.root.appendingPathComponent("fake-codex")
        try Data(Self.fakeAppServer.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let renewed = jwt(expiresIn: 864_000)
        let auth = #"{"auth_mode":"chatgpt","tokens":{"access_token":"\#(renewed)","account_id":"acct"}}"#

        let refresher = CodexAppServerLoginRefresher(executable: script, timeout: 10)
        try await refresher.refreshLogin(codexHome: home.root, environment: ["NEW_AUTH": auth])
        #expect(try home.accessToken() == renewed)
    }

    @Test("A Codex that never answers times out")
    func appServerTimeout() async throws {
        let home = try CodexHome(accessToken: jwt(expiresIn: -60))
        defer { home.remove() }
        let script = home.root.appendingPathComponent("silent-codex")
        try Data("#!/bin/sh\nwhile IFS= read -r line; do :; done\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        await #expect(throws: ProviderFetchError.self) {
            try await CodexAppServerLoginRefresher(executable: script, timeout: 1).refreshLogin(codexHome: home.root, environment: [:])
        }
        #expect(Date().timeIntervalSince(started) < 8)
    }

    /// Answers like `codex app-server`: initialize, then account/read, writing
    /// $NEW_AUTH to auth.json when asked to refresh.
    static let fakeAppServer = #"""
    #!/bin/sh
    while IFS= read -r line; do
      case "$line" in
        *'"method":"initialize"'*)
          printf '%s\n' '{"id":1,"result":{"userAgent":"fake"}}' ;;
        *'"method":"account/read"'*)
          case "$line" in *'"refreshToken":true'*) printf '%s' "$NEW_AUTH" > "$CODEX_HOME/auth.json" ;; esac
          printf '%s\n' '{"method":"account/updated","params":{}}'
          printf '%s\n' '{"id":2,"result":{"account":null,"requiresOpenaiAuth":true}}' ;;
      esac
    done
    """#
}

// MARK: - Gemini

private let geminiTokenCalls = Counter()

/// Google's token endpoint and the Code Assist API. Refresh tokens starting with
/// "revoked" are refused; access tokens other than "renewed" and "valid" get 401.
private final class GeminiRefreshStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        var status = 200
        var body = "{}"
        if url.host == "oauth2.googleapis.com" {
            let form = requestBody(request)
            let fields = Dictionary(uniqueKeysWithValues: form.split(separator: "&").map { pair -> (String, String) in
                let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
                return (parts[0], (parts.count > 1 ? parts[1] : "").removingPercentEncoding ?? "")
            })
            let refreshToken = fields["refresh_token"] ?? ""
            geminiTokenCalls.increment(refreshToken)
            if fields["grant_type"] != "refresh_token" || fields["client_id"] != "test-client.apps.googleusercontent.com"
                || fields["client_secret"] != "test-secret" {
                status = 401
                body = #"{"error":"invalid_client"}"#
            } else if refreshToken.hasPrefix("revoked") {
                status = 400
                body = #"{"error":"invalid_grant"}"#
            } else {
                body = #"{"access_token":"renewed","expires_in":3599,"token_type":"Bearer"}"#
            }
        } else {
            let token = request.value(forHTTPHeaderField: "Authorization")
            if token != "Bearer renewed" && token != "Bearer valid" {
                status = 401
            } else if url.path.hasSuffix(":loadCodeAssist") {
                body = #"{"cloudaicompanionProject":"test-project","currentTier":{"id":"free-tier"}}"#
            } else {
                body = #"{"buckets":[{"modelId":"gemini-2.5-pro","remainingFraction":0.75,"resetTime":"2026-12-10T00:00:00Z"}]}"#
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private struct GeminiHome {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-refresh-\(UUID().uuidString)")
    var credentials: URL { root.appendingPathComponent(".gemini/oauth_creds.json") }

    init(accessToken: String, refreshToken: String?, expiresIn: TimeInterval) throws {
        try FileManager.default.createDirectory(at: credentials.deletingLastPathComponent(), withIntermediateDirectories: true)
        var json: [String: Any] = [
            "access_token": accessToken,
            "expiry_date": (Date().timeIntervalSince1970 + expiresIn) * 1000,
            "token_type": "Bearer",
        ]
        json["refresh_token"] = refreshToken
        try JSONSerialization.data(withJSONObject: json).write(to: credentials)
    }

    func strategy(session: URLSession, client: GeminiOAuthClient? = GeminiOAuthClient(id: "test-client.apps.googleusercontent.com", secret: "test-secret")) -> GeminiCLIStrategy {
        GeminiCLIStrategy(session: session, homeDirectory: root, tokenCache: GeminiTokenCache(), oauthClient: { client })
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Suite("Gemini token refresh")
struct GeminiTokenRefreshTests {
    private let context = ProviderFetchContext(runtime: .app, environment: [:])

    @Test("An expired token is renewed in memory and the CLI's file is left alone")
    func expiredToken() async throws {
        let refreshToken = "refresh-\(UUID().uuidString)"
        let home = try GeminiHome(accessToken: "stale", refreshToken: refreshToken, expiresIn: -60)
        defer { home.remove() }
        let before = try Data(contentsOf: home.credentials)
        let session = stubSession(GeminiRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let strategy = home.strategy(session: session)

        let first = try await strategy.fetch(context)
        #expect(first.usage.primary?.usedPercent == 25)
        #expect(first.usage.identity?.plan == "Free")
        _ = try await strategy.fetch(context)

        #expect(geminiTokenCalls.count(refreshToken) == 1)
        #expect(try Data(contentsOf: home.credentials) == before)
    }

    @Test("A token the server rejects is renewed once and the request retried")
    func rejectedToken() async throws {
        let refreshToken = "refresh-\(UUID().uuidString)"
        let home = try GeminiHome(accessToken: "rejected", refreshToken: refreshToken, expiresIn: 3000)
        defer { home.remove() }
        let session = stubSession(GeminiRefreshStub.self)
        defer { session.invalidateAndCancel() }

        let result = try await home.strategy(session: session).fetch(context)
        #expect(result.usage.primary?.label == "Pro")
        #expect(geminiTokenCalls.count(refreshToken) == 1)
    }

    @Test("A valid token is used without refreshing")
    func validToken() async throws {
        let refreshToken = "refresh-\(UUID().uuidString)"
        let home = try GeminiHome(accessToken: "valid", refreshToken: refreshToken, expiresIn: 3000)
        defer { home.remove() }
        let session = stubSession(GeminiRefreshStub.self)
        defer { session.invalidateAndCancel() }

        _ = try await home.strategy(session: session).fetch(context)
        #expect(geminiTokenCalls.count(refreshToken) == 0)
    }

    @Test("A revoked sign-in, or no way to renew it, asks to sign in again")
    func cannotRenew() async throws {
        let session = stubSession(GeminiRefreshStub.self)
        defer { session.invalidateAndCancel() }

        let revoked = try GeminiHome(accessToken: "stale", refreshToken: "revoked-\(UUID().uuidString)", expiresIn: -60)
        defer { revoked.remove() }
        let noRefreshToken = try GeminiHome(accessToken: "stale", refreshToken: nil, expiresIn: -60)
        defer { noRefreshToken.remove() }
        for home in [revoked, noRefreshToken] {
            do {
                _ = try await home.strategy(session: session).fetch(context)
                Issue.record("Expected a sign-in error")
            } catch ProviderFetchError.authenticationRequired(.gemini, let message) {
                #expect(message == GeminiTokenRefresh.signInAgain)
            }
        }

        let noCLI = try GeminiHome(accessToken: "stale", refreshToken: "refresh-\(UUID().uuidString)", expiresIn: -60)
        defer { noCLI.remove() }
        do {
            _ = try await noCLI.strategy(session: session, client: nil).fetch(context)
            Issue.record("Expected a sign-in error")
        } catch ProviderFetchError.authenticationRequired(.gemini, let message) {
            #expect(message?.contains("Gemini CLI was not found") == true)
        }
    }

    @Test("The OAuth client is read from the installed CLI's JavaScript")
    func clientFromCLI() throws {
        let bundled = #"var OAUTH_SCOPE = ["x"];\nvar OAUTH_CLIENT_ID = "123-abc.apps.googleusercontent.com";\nvar OAUTH_CLIENT_SECRET = "shipped-secret";"#
        #expect(GeminiOAuthClientLocator.parse(bundled) == GeminiOAuthClient(id: "123-abc.apps.googleusercontent.com", secret: "shipped-secret"))
        let source = "const OAUTH_CLIENT_ID =\n  '123-abc.apps.googleusercontent.com';\nconst OAUTH_CLIENT_SECRET = 'older-secret';"
        #expect(GeminiOAuthClientLocator.parse(source)?.secret == "older-secret")
        #expect(GeminiOAuthClientLocator.parse("const OAUTH_CLIENT_SECRET = 'no-id';") == nil)
    }

    @Test("Bundle chunks are searched largest first")
    func scriptOrder() throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-package-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: package) }
        let bundle = package.appendingPathComponent("bundle")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data("small".utf8).write(to: bundle.appendingPathComponent("gemini.js"))
        try Data(String(repeating: "x", count: 4096).utf8).write(to: bundle.appendingPathComponent("chunk-big.js"))
        try Data("ignored".utf8).write(to: bundle.appendingPathComponent("notes.txt"))
        #expect(GeminiOAuthClientLocator.scriptFiles(in: package).map(\.lastPathComponent) == ["chunk-big.js", "gemini.js"])
    }

    @Test("A client Google does not recognise is not reported as a sign-in problem")
    func rejectedClient() async throws {
        let refreshToken = "refresh-\(UUID().uuidString)"
        let home = try GeminiHome(accessToken: "stale", refreshToken: refreshToken, expiresIn: -60)
        defer { home.remove() }
        let session = stubSession(GeminiRefreshStub.self)
        defer { session.invalidateAndCancel() }
        let strategy = home.strategy(session: session, client: GeminiOAuthClient(id: "other.apps.googleusercontent.com", secret: "other"))
        do {
            _ = try await strategy.fetch(context)
            Issue.record("Expected an error")
        } catch ProviderFetchError.apiError(let message) {
            #expect(message.contains("invalid_client"))
        }
    }

    @Test("Form values are percent-encoded")
    func formEncoding() {
        #expect(GeminiTokenRefresh.formBody([("refresh_token", "1//a+b=c&d"), ("grant_type", "refresh_token")])
            == "refresh_token=1%2F%2Fa%2Bb%3Dc%26d&grant_type=refresh_token")
    }
}

/// Opt-in check against a real Gemini CLI package and Google's real token
/// endpoint. Set CT_GEMINI_PACKAGE to an unpacked `@google/gemini-cli` folder.
/// A made-up refresh token is sent, so Google answers invalid_grant if, and
/// only if, it accepts the client found in the package.
@Suite("Gemini CLI package (opt-in)")
struct GeminiInstalledPackageTests {
    @Test("Finds the CLI's client and Google accepts it", .enabled(if: ProcessInfo.processInfo.environment["CT_GEMINI_PACKAGE"] != nil))
    func realPackage() async throws {
        let package = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CT_GEMINI_PACKAGE"]!)
        let started = Date()
        let client = try #require(GeminiOAuthClientLocator.client(inPackage: package))
        print("Found the Gemini CLI client in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        #expect(client.id.hasSuffix(".apps.googleusercontent.com"))

        do {
            _ = try await GeminiTokenRefresh.refresh(refreshToken: "1//made-up-token-for-testing", client: client, session: .shared)
            Issue.record("A made-up refresh token should be refused")
        } catch ProviderFetchError.authenticationRequired(.gemini, let message) {
            #expect(message == GeminiTokenRefresh.signInAgain)
        }
    }
}
