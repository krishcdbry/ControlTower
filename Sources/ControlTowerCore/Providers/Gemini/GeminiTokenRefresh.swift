import Foundation

/// The OAuth client the Gemini CLI signs in with. A refresh token only works with
/// the client it was issued to, so refreshing needs the CLI's own client.
struct GeminiOAuthClient: Sendable, Equatable {
    let id: String
    let secret: String
}

/// Finds the Gemini CLI's OAuth client in its installed package rather than
/// keeping a copy here: Google documents installed-app client secrets as public,
/// and the CLI ships them in its JavaScript as `OAUTH_CLIENT_ID` and
/// `OAUTH_CLIENT_SECRET`.
enum GeminiOAuthClientLocator {
    private static let cache = Cache()

    static func locate() -> GeminiOAuthClient? {
        if let cached = cache.value { return cached }
        for package in packageDirectories() {
            if let client = client(inPackage: package) {
                cache.value = client
                return client
            }
        }
        return nil
    }

    static func client(inPackage package: URL) -> GeminiOAuthClient? {
        for file in scriptFiles(in: package) {
            guard let data = try? Data(contentsOf: file, options: .alwaysMapped),
                  let marker = data.range(of: Data("OAUTH_CLIENT_SECRET".utf8)) else { continue }
            // The two constants sit next to each other; read a window around them.
            let start = max(data.startIndex, marker.lowerBound - 4096)
            let end = min(data.endIndex, marker.upperBound + 4096)
            if let client = parse(String(decoding: data[start..<end], as: UTF8.self)) {
                return client
            }
        }
        return nil
    }

    static func parse(_ source: String) -> GeminiOAuthClient? {
        func constant(_ name: String) -> String? {
            let pattern = name + #"\s*=\s*["']([^"']+)["']"#
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
                  let range = Range(match.range(at: 1), in: source) else { return nil }
            return String(source[range])
        }
        guard let id = constant("OAUTH_CLIENT_ID"), id.hasSuffix(".apps.googleusercontent.com"),
              let secret = constant("OAUTH_CLIENT_SECRET"), !secret.isEmpty else { return nil }
        return GeminiOAuthClient(id: id, secret: secret)
    }

    /// Install locations of the `@google/gemini-cli` npm package.
    static func packageDirectories(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [URL] {
        let fm = FileManager.default
        var candidates: [URL] = []

        // Follow the `gemini` command back to its package.
        if let executable = CLIExecutor.findExecutable("gemini") {
            var url = executable.resolvingSymlinksInPath().deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(url)
                url = url.deletingLastPathComponent()
            }
        }

        let roots = [
            "/opt/homebrew/lib/node_modules",
            "/usr/local/lib/node_modules",
            home.appendingPathComponent(".npm-global/lib/node_modules").path,
        ]
        candidates += roots.map { URL(fileURLWithPath: $0).appendingPathComponent("@google/gemini-cli") }
        for parent in ["/opt/homebrew/Cellar/gemini-cli", "/usr/local/Cellar/gemini-cli", home.appendingPathComponent(".nvm/versions/node").path] {
            for version in (try? fm.contentsOfDirectory(atPath: parent)) ?? [] {
                let base = URL(fileURLWithPath: parent).appendingPathComponent(version)
                candidates.append(base.appendingPathComponent("libexec/lib/node_modules/@google/gemini-cli"))
                candidates.append(base.appendingPathComponent("lib/node_modules/@google/gemini-cli"))
            }
        }

        var seen = Set<String>()
        return candidates.filter { url in
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted,
                  let data = try? Data(contentsOf: url.appendingPathComponent("package.json")),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return json["name"] as? String == "@google/gemini-cli"
        }
    }

    /// Script files that may hold the constants, most likely first: the source
    /// file in older releases, then the bundle's largest chunks.
    static func scriptFiles(in package: URL) -> [URL] {
        let fm = FileManager.default
        var files = [
            package.appendingPathComponent("node_modules/@google/gemini-cli-core/dist/src/code_assist/oauth2.js"),
            package.appendingPathComponent("dist/src/code_assist/oauth2.js"),
        ].filter { fm.fileExists(atPath: $0.path) }

        let bundle = package.appendingPathComponent("bundle")
        let bundled = ((try? fm.contentsOfDirectory(at: bundle, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .filter { $0.pathExtension == "js" }
            .map { ($0, (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        files += bundled
        return files
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: GeminiOAuthClient?
        var value: GeminiOAuthClient? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}

/// Access tokens refreshed for the Gemini CLI's sign-in. Google does not rotate
/// refresh tokens, so the refreshed token is kept here and the CLI's own
/// credentials file is never written.
public actor GeminiTokenCache {
    public static let shared = GeminiTokenCache()

    private var refreshToken: String?
    private var accessToken: String?
    private var expiresAt: Date?

    public init() {}

    func token(for refreshToken: String, now: Date) -> String? {
        guard refreshToken == self.refreshToken, let accessToken, let expiresAt,
              expiresAt > now.addingTimeInterval(60) else { return nil }
        return accessToken
    }

    func store(_ accessToken: String, expiresAt: Date, for refreshToken: String) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.expiresAt = expiresAt
    }

    func clear() {
        refreshToken = nil
        accessToken = nil
        expiresAt = nil
    }
}

enum GeminiTokenRefresh {
    static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    static let signInAgain = "Gemini sign-in expired. Run gemini in Terminal to sign in again."

    /// Exchanges the CLI's refresh token for a new access token.
    static func refresh(
        refreshToken: String,
        client: GeminiOAuthClient,
        session: URLSession,
        now: Date = Date()
    ) async throws -> (accessToken: String, expiresAt: Date) {
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(formBody([
            ("client_id", client.id),
            ("client_secret", client.secret),
            ("refresh_token", refreshToken),
            ("grant_type", "refresh_token"),
        ]).utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.parseError("Invalid token response")
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        switch http.statusCode {
        case 200:
            guard let token = json?["access_token"] as? String, !token.isEmpty else {
                throw ProviderFetchError.parseError("Token response had no access token")
            }
            let lifetime = (json?["expires_in"] as? NSNumber)?.doubleValue ?? 3600
            return (token, now.addingTimeInterval(lifetime))
        case 400, 401:
            if json?["error"] as? String == "invalid_grant" {
                // The sign-in was revoked or has expired for good.
                throw ProviderFetchError.authenticationRequired(.gemini, message: signInAgain)
            }
            // invalid_client and similar: signing in again would not help.
            throw ProviderFetchError.apiError("Google refused the Gemini CLI's sign-in client (\(json?["error"] as? String ?? "HTTP \(http.statusCode)")). Updating the Gemini CLI may fix this.")
        default:
            throw ProviderFetchError.networkError("Google token refresh failed (HTTP \(http.statusCode))")
        }
    }

    static func formBody(_ fields: [(String, String)]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)"
        }.joined(separator: "&")
    }
}
