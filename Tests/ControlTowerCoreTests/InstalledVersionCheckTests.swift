import Foundation
import Testing
@testable import ControlTowerCore

@Suite("Installed version check")
struct InstalledVersionCheckTests {
    private let running: [String: Any] = ["CFBundleShortVersionString": "1.2.2", "CFBundleVersion": "108"]

    @Test("Reports the installed version when a different build replaced the running one")
    func reportsReplacedBuild() {
        let installed: [String: Any] = ["CFBundleShortVersionString": "1.2.6", "CFBundleVersion": "112"]
        #expect(InstalledVersionCheck.pendingVersion(running: running, installed: installed) == "1.2.6")
    }

    @Test("Reports nothing when the same build is on disk")
    func sameBuild() {
        #expect(InstalledVersionCheck.pendingVersion(running: running, installed: running) == nil)
    }

    @Test("Reports nothing outside an app bundle or when the copy on disk is gone")
    func missingInfo() {
        let installed: [String: Any] = ["CFBundleShortVersionString": "1.2.6", "CFBundleVersion": "112"]
        #expect(InstalledVersionCheck.pendingVersion(running: [:], installed: installed) == nil)
        #expect(InstalledVersionCheck.pendingVersion(running: running, installed: nil) == nil)
    }

    @Test("Falls back to the build number when the installed copy has no version string")
    func buildOnly() {
        #expect(InstalledVersionCheck.pendingVersion(running: running, installed: ["CFBundleVersion": "112"]) == "112")
    }

    @Test("Reads Info.plist from disk")
    func readsInfoPlist() throws {
        let bundle = FileManager.default.temporaryDirectory
            .appendingPathComponent("InstalledVersionCheck-\(UUID().uuidString).app")
        let contents = bundle.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }

        let plist: [String: Any] = ["CFBundleShortVersionString": "1.2.6", "CFBundleVersion": "112"]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        let info = InstalledVersionCheck.installedInfo(bundleURL: bundle)
        #expect(info?["CFBundleVersion"] as? String == "112")
        #expect(InstalledVersionCheck.pendingVersion(running: running, installed: info) == "1.2.6")
    }
}
