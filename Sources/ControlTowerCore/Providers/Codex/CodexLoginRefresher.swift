import Foundation

/// Renews the ChatGPT login that Codex keeps in `auth.json`.
///
/// OpenAI refresh tokens are single use: each refresh returns a new one, and the
/// old one stops working. Control Tower therefore never refreshes the login
/// itself. It asks Codex to, so Codex rotates the token, writes `auth.json` under
/// its own lock, and other Codex processes pick up the change.
public protocol CodexLoginRefreshing: Sendable {
    func refreshLogin(codexHome: URL, environment: [String: String]) async throws
}

/// Asks `codex app-server` to refresh the login (`account/read` with
/// `refreshToken: true`), the same flow Codex runs on its own.
public struct CodexAppServerLoginRefresher: CodexLoginRefreshing {
    private let executable: URL?
    private let timeout: TimeInterval

    public init(executable: URL? = nil, timeout: TimeInterval = 30) {
        self.executable = executable
        self.timeout = timeout
    }

    public func refreshLogin(codexHome: URL, environment: [String: String]) async throws {
        guard let codex = executable ?? Self.findCodex() else {
            throw ProviderFetchError.authenticationRequired(.codex, message: CodexLogin.signInAgain)
        }
        var childEnvironment = ProcessInfo.processInfo.environment
        for (key, value) in environment { childEnvironment[key] = value }
        childEnvironment["CODEX_HOME"] = codexHome.path
        let timeout = self.timeout
        try await Task.detached {
            try Self.runAppServer(codex, environment: childEnvironment, timeout: timeout)
        }.value
    }

    /// The `codex` command, or the copy bundled with the ChatGPT or Codex apps.
    static func findCodex() -> URL? {
        if let found = CLIExecutor.findExecutable("codex") { return found }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let bundled = [
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
            "/Applications/Codex.app/Contents/Resources/codex",
            "\(home)/.npm-global/bin/codex",
        ]
        return bundled.first { FileManager.default.isExecutableFile(atPath: $0) }.map(URL.init(fileURLWithPath:))
    }

    private static func runAppServer(_ codex: URL, environment: [String: String], timeout: TimeInterval) throws {
        let process = Process()
        process.executableURL = codex
        process.arguments = ["app-server"]
        process.environment = environment
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        let lines = LineCollector()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                lines.finish()
            } else {
                lines.append(data)
            }
        }

        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw ProviderFetchError.commandFailed("Could not start Codex: \(error.localizedDescription)")
        }
        defer {
            // Closing stdin tells Codex to exit; give it a moment to finish
            // saving before stopping it.
            try? input.fileHandleForWriting.close()
            let exitBy = Date().addingTimeInterval(3)
            while process.isRunning && Date() < exitBy {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                process.terminate()
            }
        }

        let deadline = Date().addingTimeInterval(timeout)
        func send(_ message: [String: Any]) throws {
            var data = try JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes])
            data.append(0x0A)
            try input.fileHandleForWriting.write(contentsOf: data)
        }
        func response(to id: Int) throws -> [String: Any] {
            while let line = lines.next(before: deadline) {
                guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                      (message["id"] as? NSNumber)?.intValue == id else { continue }
                if let error = message["error"] as? [String: Any] {
                    throw ProviderFetchError.commandFailed("Codex: \(error["message"] as? String ?? "request failed")")
                }
                return message
            }
            throw ProviderFetchError.timeout(.codex)
        }

        try send(["id": 1, "method": "initialize", "params": [
            "clientInfo": ["name": "controltower", "title": "Control Tower", "version": "1"],
        ]])
        _ = try response(to: 1)
        try send(["method": "initialized"])
        try send(["id": 2, "method": "account/read", "params": ["refreshToken": true]])
        // A failed refresh still answers, with no account; the caller checks
        // auth.json to see whether the login was renewed.
        _ = try response(to: 2)
    }
}

/// Collects newline-delimited output from a pipe for a reader on another thread.
private final class LineCollector: @unchecked Sendable {
    private let condition = NSCondition()
    private var buffer = Data()
    private var lines: [String] = []
    private var finished = false

    func append(_ data: Data) {
        condition.lock()
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...newline)
        }
        condition.broadcast()
        condition.unlock()
    }

    func finish() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    /// The next line, or nil once the output ends or the deadline passes.
    func next(before deadline: Date) -> String? {
        condition.lock()
        defer { condition.unlock() }
        while lines.isEmpty && !finished {
            if !condition.wait(until: deadline) { return nil }
        }
        return lines.isEmpty ? nil : lines.removeFirst()
    }
}

/// Lets one refresh run at a time and, after one fails, waits before trying
/// again so a signed-out Codex does not start a process on every refresh.
public actor CodexLoginRefreshGate {
    public static let shared = CodexLoginRefreshGate()

    private let retryDelay: TimeInterval
    private var inFlight: Task<Void, Error>?
    private var lastFailure: Date?

    public init(retryDelay: TimeInterval = 15 * 60) {
        self.retryDelay = retryDelay
    }

    func run(now: Date = Date(), _ operation: @escaping @Sendable () async throws -> Void) async throws {
        if let inFlight {
            return try await inFlight.value
        }
        if let lastFailure, now.timeIntervalSince(lastFailure) < retryDelay {
            throw ProviderFetchError.authenticationRequired(.codex, message: CodexLogin.signInAgain)
        }
        let task = Task { try await operation() }
        inFlight = task
        defer { inFlight = nil }
        do {
            try await task.value
            lastFailure = nil
        } catch {
            lastFailure = now
            throw error
        }
    }
}

enum CodexLogin {
    static let signInAgain = "Codex sign-in expired. Open Codex to sign in again."

    /// Expiry of a JWT access token, if it can be read.
    static func expiry(ofJWT token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let exp = (claims["exp"] as? NSNumber)?.doubleValue else { return nil }
        return Date(timeIntervalSince1970: exp)
    }
}
