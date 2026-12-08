import CommonCrypto
import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Chromium cookie decryption")
struct CookieDecryptionTests {
    private let key: Data
    private let iv = Data(repeating: 0x20, count: 16)

    init() throws {
        self.key = try BrowserCookieClient.deriveKey(password: Data("test-safe-storage-password".utf8))
    }

    private func encrypt(_ plaintext: Data) throws -> Data {
        Data("v10".utf8) + (try BrowserCookieClient.aes128CBCEncrypt(plaintext, key: self.key, iv: self.iv))
    }

    @Test("Older databases store the value alone")
    func decryptsLegacyValue() throws {
        let value = "user_01ABCDEF%3A%3AeyJhbGciOiJIUzI1NiJ9.payload.signature"
        let blob = try encrypt(Data(value.utf8))
        #expect(try BrowserCookieClient.decryptChromiumValue(blob, key: self.key, dbVersion: 23) == value)
    }

    @Test("Version 24+ databases prefix SHA-256 of the host, which is dropped")
    func dropsHostDigestPrefix() throws {
        let value = "short"
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        let host = Data(".cursor.com".utf8)
        host.withUnsafeBytes { _ = CC_SHA256($0.baseAddress, CC_LONG(host.count), &digest) }
        let blob = try encrypt(Data(digest) + Data(value.utf8))
        #expect(try BrowserCookieClient.decryptChromiumValue(blob, key: self.key, dbVersion: 24) == value)
    }

    @Test("Unencrypted values pass through")
    func passesThroughPlainValues() throws {
        #expect(try BrowserCookieClient.decryptChromiumValue(Data("plain".utf8), key: self.key, dbVersion: 24) == "plain")
    }

    @Test("Key derivation matches Chromium's parameters")
    func derivesSixteenByteKey() {
        #expect(self.key.count == 16)
    }
}
