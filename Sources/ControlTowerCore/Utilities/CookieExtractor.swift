import CommonCrypto
import Foundation
import GRDB

/// Reads a site's cookies from Chromium-based browsers (Chrome, Arc, Brave,
/// Edge, Vivaldi, Opera) so providers such as Cursor can reuse the user's
/// existing web login.
///
/// Chromium encrypts cookie values with a key kept in the login keychain
/// ("Chrome Safe Storage" and friends). Reading that key from another app
/// shows a macOS password dialog, so this client:
/// - looks for the wanted cookies first, without decrypting anything, and only
///   asks for a browser's key when that browser actually holds them;
/// - reads the key silently in the background (`allowUI: false`) and only lets
///   macOS ask when the user started the refresh;
/// - keeps derived keys in memory, since a browser's key never changes.
public final class BrowserCookieClient: @unchecked Sendable {
    public init() {}

    /// Cookie record from browser database
    public struct CookieRecord: Sendable {
        public let name: String
        public let value: String
        public let domain: String
        public let path: String
        public let expiresAt: Date?
        public let isSecure: Bool
        public let isHttpOnly: Bool
    }

    /// Source of cookies (browser + profile)
    public struct CookieSource: Sendable {
        public let label: String
        public let records: [CookieRecord]
    }

    /// Query for cookies
    public struct CookieQuery: Sendable {
        public let domains: [String]
        public let names: Set<String>?

        public init(domains: [String], names: Set<String>? = nil) {
            self.domains = domains
            self.names = names
        }

        public var origin: String {
            domains.first ?? ""
        }
    }

    private let lock = NSLock()
    private var derivedKeys: [Browser: Data] = [:]

    // MARK: - Public API

    /// Every cookie database the browser has, one per profile ("Default",
    /// "Profile 1", ...), in both the legacy and the `Network/` location.
    public static func cookieDatabases(for browser: Browser) -> [URL] {
        guard let root = browser.userDataDirectory else { return [] }
        let fm = FileManager.default
        var profileDirs = [root]
        if let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
            profileDirs += entries
                .filter { $0.lastPathComponent == "Default" || $0.lastPathComponent.hasPrefix("Profile ") }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return profileDirs.flatMap { dir in
            [dir.appendingPathComponent("Network/Cookies"), dir.appendingPathComponent("Cookies")]
        }
        .filter { fm.fileExists(atPath: $0.path) }
    }

    /// Whether any profile of the browser has a cookie database at all.
    public static func hasCookieDatabase(_ browser: Browser) -> Bool {
        !cookieDatabases(for: browser).isEmpty
    }

    /// Extract cookies matching the query from every profile of the browser.
    /// The browser's keychain key is read only if a profile holds a matching
    /// cookie; with `allowUI: false` that read never shows a dialog.
    public func records(
        matching query: CookieQuery,
        in browser: Browser,
        allowUI: Bool = true,
        logger: ((String) -> Void)? = nil
    ) throws -> [CookieSource] {
        guard browser.isChromiumBased else {
            throw CookieError.unsupportedBrowser("\(browser.displayName) is not Chromium-based")
        }

        let databases = Self.cookieDatabases(for: browser)
        guard !databases.isEmpty else {
            throw CookieError.browserNotFound(browser.displayName)
        }

        var sources: [CookieSource] = []
        var readableDatabase = false
        for database in databases {
            let rows: [EncryptedCookie]
            let dbVersion: Int
            do {
                (rows, dbVersion) = try Self.readEncryptedCookies(at: database, query: query)
                readableDatabase = true
            } catch {
                logger?("Cannot read \(database.path): \(error)")
                continue
            }
            guard !rows.isEmpty else { continue }

            let key = try self.encryptionKey(for: browser, allowUI: allowUI)
            let records = rows.compactMap { row -> CookieRecord? in
                let value: String
                if let blob = row.encryptedValue, !blob.isEmpty {
                    guard let decrypted = try? Self.decryptChromiumValue(blob, key: key, dbVersion: dbVersion) else {
                        logger?("Failed to decrypt cookie \(row.name)")
                        return nil
                    }
                    value = decrypted
                } else {
                    value = row.plainValue ?? ""
                }
                return CookieRecord(
                    name: row.name,
                    value: value,
                    domain: row.domain,
                    path: row.path,
                    expiresAt: row.expiresAt,
                    isSecure: row.isSecure,
                    isHttpOnly: row.isHttpOnly
                )
            }
            if !records.isEmpty {
                let profile = database.deletingLastPathComponent().lastPathComponent == "Network"
                    ? database.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    : database.deletingLastPathComponent().lastPathComponent
                let label = profile == "Default" ? browser.displayName : "\(browser.displayName) (\(profile))"
                sources.append(CookieSource(label: label, records: records))
            }
        }

        if !readableDatabase {
            throw CookieError.accessDenied(
                "Cannot read \(browser.displayName)'s cookies. Give Control Tower Full Disk Access in System Settings > Privacy & Security."
            )
        }
        return sources
    }

    /// Convert records to HTTPCookie objects
    public static func makeHTTPCookies(_ records: [CookieRecord], origin: String) -> [HTTPCookie] {
        records.compactMap { record in
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: record.name,
                .value: record.value,
                .domain: record.domain,
                .path: record.path,
            ]

            if let expires = record.expiresAt {
                properties[.expires] = expires
            }
            if record.isSecure {
                properties[.secure] = true
            }

            return HTTPCookie(properties: properties)
        }
    }

    // MARK: - Database

    private struct EncryptedCookie {
        let name: String
        let encryptedValue: Data?
        let plainValue: String?
        let domain: String
        let path: String
        let expiresAt: Date?
        let isSecure: Bool
        let isHttpOnly: Bool
    }

    /// Reads matching rows from a private copy of the database (the browser
    /// keeps the original locked). Nothing is decrypted here.
    private static func readEncryptedCookies(at database: URL, query: CookieQuery) throws -> ([EncryptedCookie], Int) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ct-cookies-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let copy = tempDir.appendingPathComponent("Cookies")
        try fm.copyItem(at: database, to: copy)
        // Recent writes may still be in the write-ahead log.
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: database.path + suffix)
            if fm.fileExists(atPath: sidecar.path) {
                try? fm.copyItem(at: sidecar, to: URL(fileURLWithPath: copy.path + suffix))
            }
        }

        let queue = try DatabaseQueue(path: copy.path)
        return try queue.read { db in
            let version: Int = {
                guard let value = try? DatabaseValue.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'version'") else {
                    return 0
                }
                switch value.storage {
                case let .int64(number): return Int(number)
                case let .string(text): return Int(text) ?? 0
                default: return 0
                }
            }()

            let domainClause = query.domains.map { _ in "host_key LIKE ?" }.joined(separator: " OR ")
            var arguments: [any DatabaseValueConvertible] = query.domains.map { "%\($0)" }
            var sql = """
                SELECT name, encrypted_value, value, host_key, path, expires_utc, is_secure, is_httponly
                FROM cookies WHERE (\(domainClause))
                """
            if let names = query.names, !names.isEmpty {
                sql += " AND name IN (\(names.map { _ in "?" }.joined(separator: ",")))"
                arguments += names.sorted().map { $0 as any DatabaseValueConvertible }
            }
            sql += " ORDER BY creation_utc DESC"

            let rows = try Row.fetchAll(db, sql: sql, arguments: StatementArguments(arguments))
            let cookies = rows.compactMap { row -> EncryptedCookie? in
                guard let name: String = row["name"] else { return nil }
                let expiresUTC: Int64 = row["expires_utc"] ?? 0
                let isSecure: Int64 = row["is_secure"] ?? 0
                let isHttpOnly: Int64 = row["is_httponly"] ?? 0
                return EncryptedCookie(
                    name: name,
                    encryptedValue: row["encrypted_value"],
                    plainValue: row["value"],
                    domain: row["host_key"] ?? "",
                    path: row["path"] ?? "/",
                    expiresAt: chromeTimestampToDate(expiresUTC),
                    isSecure: isSecure != 0,
                    isHttpOnly: isHttpOnly != 0
                )
            }
            return (cookies, version)
        }
    }

    /// Chrome timestamps are microseconds since 1601-01-01.
    private static func chromeTimestampToDate(_ value: Int64) -> Date? {
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: Double(value) / 1_000_000 - 11_644_473_600)
    }

    // MARK: - Keychain

    private func encryptionKey(for browser: Browser, allowUI: Bool) throws -> Data {
        self.lock.lock()
        let cached = self.derivedKeys[browser]
        self.lock.unlock()
        if let cached { return cached }

        let service = browser.keychainService
        guard !service.isEmpty else {
            throw CookieError.unsupportedBrowser("No keychain service for \(browser.displayName)")
        }

        switch KeychainAccess.readGenericPassword(service: service, allowUI: allowUI) {
        case let .success(password):
            let key = try Self.deriveKey(password: password)
            self.lock.lock()
            self.derivedKeys[browser] = key
            self.lock.unlock()
            return key
        case .needsUserApproval:
            throw CookieError.keychainApprovalNeeded(service)
        case .denied:
            throw CookieError.accessDenied("Keychain access to \(service) was declined.")
        case .notFound:
            throw CookieError.accessDenied("\(service) is not in the keychain.")
        case let .failed(status):
            throw CookieError.accessDenied("Cannot read \(service) from the keychain (status \(status)).")
        }
    }

    /// Chromium on macOS: PBKDF2-HMAC-SHA1, salt "saltysalt", 1003 rounds, 16-byte key.
    static func deriveKey(password: Data) throws -> Data {
        let salt = Data("saltysalt".utf8)
        var derivedKey = Data(count: kCCKeySizeAES128)
        let keyLength = derivedKey.count
        let result = derivedKey.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                password.withUnsafeBytes { passwordBytes in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBytes.baseAddress?.assumingMemoryBound(to: Int8.self),
                        password.count,
                        saltBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        1003,
                        derivedBytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        keyLength
                    )
                }
            }
        }
        guard result == kCCSuccess else {
            throw CookieError.decryptionFailed("Key derivation failed")
        }
        return derivedKey
    }

    // MARK: - Decryption

    /// Decrypts a Chromium `encrypted_value` on macOS: "v10" + AES-128-CBC with
    /// an IV of 16 spaces. Databases at schema version 24 or later prepend
    /// SHA-256(host) to the plaintext, which is dropped.
    static func decryptChromiumValue(_ blob: Data, key: Data, dbVersion: Int) throws -> String {
        let prefix = blob.prefix(3)
        guard prefix == Data("v10".utf8) || prefix == Data("v11".utf8) else {
            // Not encrypted.
            return String(decoding: blob, as: UTF8.self)
        }
        let ciphertext = Data(blob.dropFirst(3))
        var plaintext = try aes128CBCDecrypt(ciphertext, key: key, iv: Data(repeating: 0x20, count: 16))
        if dbVersion >= 24, plaintext.count >= 32 {
            plaintext = Data(plaintext.dropFirst(32))
        }
        guard let value = String(data: plaintext, encoding: .utf8) else {
            throw CookieError.decryptionFailed("Decrypted cookie is not UTF-8")
        }
        return value
    }

    static func aes128CBCDecrypt(_ ciphertext: Data, key: Data, iv: Data) throws -> Data {
        try aes128CBC(CCOperation(kCCDecrypt), ciphertext, key: key, iv: iv)
    }

    /// Exposed for tests, which build encrypted fixtures.
    static func aes128CBCEncrypt(_ plaintext: Data, key: Data, iv: Data) throws -> Data {
        try aes128CBC(CCOperation(kCCEncrypt), plaintext, key: key, iv: iv)
    }

    private static func aes128CBC(_ operation: CCOperation, _ input: Data, key: Data, iv: Data) throws -> Data {
        let bufferSize = input.count + kCCBlockSizeAES128
        var output = Data(count: bufferSize)
        var outputLength: size_t = 0
        let status = input.withUnsafeBytes { inputBytes in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            inputBytes.baseAddress, input.count,
                            outputBytes.baseAddress, bufferSize,
                            &outputLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw CookieError.decryptionFailed("AES operation failed (status: \(status))")
        }
        output.count = outputLength
        return output
    }
}

/// Shorthand for queries
public struct BrowserCookieQuery {
    public let domains: [String]
    public let names: Set<String>?

    public init(domains: [String], names: Set<String>? = nil) {
        self.domains = domains
        self.names = names
    }

    public var origin: String {
        domains.first ?? ""
    }
}

// MARK: - Browser locations

extension Browser {
    /// The browser's user-data folder, which holds one folder per profile.
    var userDataDirectory: URL? {
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
        switch self {
        case .chrome: return support.appendingPathComponent("Google/Chrome")
        case .chromeBeta: return support.appendingPathComponent("Google/Chrome Beta")
        case .chromeCanary: return support.appendingPathComponent("Google/Chrome Canary")
        case .brave: return support.appendingPathComponent("BraveSoftware/Brave-Browser")
        case .edge: return support.appendingPathComponent("Microsoft Edge")
        case .arc: return support.appendingPathComponent("Arc/User Data")
        case .vivaldi: return support.appendingPathComponent("Vivaldi")
        case .opera: return support.appendingPathComponent("com.operasoftware.Opera")
        case .firefox, .safari: return nil
        }
    }
}

// MARK: - Errors

public enum CookieError: LocalizedError, Sendable {
    case browserNotFound(String)
    case accessDenied(String)
    case unsupportedBrowser(String)
    case cookieNotFound(String)
    case decryptionFailed(String)
    /// The browser's cookie key needs a one-time keychain approval.
    case keychainApprovalNeeded(String)

    public var errorDescription: String? {
        switch self {
        case .browserNotFound(let browser):
            return "\(browser) not found"
        case .accessDenied(let message):
            return "Access denied: \(message)"
        case .unsupportedBrowser(let message):
            return "Unsupported browser: \(message)"
        case .cookieNotFound(let cookie):
            return "Cookie not found: \(cookie)"
        case .decryptionFailed(let message):
            return "Decryption failed: \(message)"
        case .keychainApprovalNeeded(let service):
            return "Needs one-time permission to read \"\(service)\" from your keychain"
        }
    }
}
