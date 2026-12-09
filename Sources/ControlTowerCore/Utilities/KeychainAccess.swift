import Foundation
#if os(macOS)
import Security
#endif

/// Reads generic-password items that belong to *other* apps (Claude Code's OAuth
/// credentials, a browser's cookie key) without ever surprising the user with a
/// password dialog.
///
/// macOS guards those items with an ACL and a partition list, so the first read
/// from Control Tower shows a "Control Tower wants to use your confidential
/// information" dialog that asks for the login password. That dialog is fine
/// when the user just clicked Refresh, and unacceptable every five minutes from
/// a background timer. Reads therefore come in two kinds:
///
/// - `allowUI: false` (background): user interaction is switched off for the
///   duration of the read, so an item Control Tower is not yet trusted for fails
///   immediately with `.needsUserApproval` instead of showing a dialog.
/// - `allowUI: true` (the user asked for it): macOS may show its dialog.
///
/// `kSecUseAuthenticationUIFail` does not suppress these dialogs for the login
/// keychain, which is why the older `SecKeychainSetUserInteractionAllowed`
/// switch is used. It is process-wide, so every read is serialized by a lock.
public enum KeychainAccess {
    public enum ReadResult: Sendable {
        case success(Data)
        case notFound
        /// The item exists but Control Tower is not trusted for it yet; a read
        /// with `allowUI: true` will ask the user.
        case needsUserApproval
        /// The user dismissed the macOS dialog.
        case denied
        case failed(Int32)
    }

    private static let lock = NSLock()

    public static func readGenericPassword(service: String, account: String? = nil, allowUI: Bool) -> ReadResult {
        #if os(macOS)
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }

        self.lock.lock()
        defer { self.lock.unlock() }

        if !allowUI {
            SecKeychainSetUserInteractionAllowed(false)
        }
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if !allowUI {
            SecKeychainSetUserInteractionAllowed(true)
        }

        switch status {
        case errSecSuccess:
            if let data = result as? Data { return .success(data) }
            return .failed(status)
        case errSecItemNotFound:
            return .notFound
        case errSecUserCanceled:
            return .denied
        case errSecInteractionNotAllowed, errSecAuthFailed:
            // With interaction switched off, an untrusted item reports one of
            // these. With interaction on, errSecAuthFailed means the password
            // was not accepted.
            return allowUI ? .denied : .needsUserApproval
        default:
            return .failed(status)
        }
        #else
        return .notFound
        #endif
    }

    /// Whether an item exists, without reading its secret. Attribute reads are
    /// not guarded by the item's ACL, so this never shows a dialog.
    public static func itemExists(service: String) -> Bool {
        #if os(macOS)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        self.lock.lock()
        defer { self.lock.unlock() }
        SecKeychainSetUserInteractionAllowed(false)
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        SecKeychainSetUserInteractionAllowed(true)
        return status == errSecSuccess
        #else
        return false
        #endif
    }
}
