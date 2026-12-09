import Foundation

/// Compares the app that is running with the copy installed on disk.
///
/// `brew upgrade` and dragging a new copy into Applications replace the files
/// but leave the old process running, so the app keeps running (and reporting)
/// the old version until it is restarted.
public enum InstalledVersionCheck {
    /// The version installed on disk when it is a different build from the one
    /// running, otherwise nil. Builds are compared, so a reinstall of the same
    /// build is not reported.
    public static func pendingVersion(running: [String: Any]?, installed: [String: Any]?) -> String? {
        guard let runningBuild = running?["CFBundleVersion"] as? String,
              let installedBuild = installed?["CFBundleVersion"] as? String,
              installedBuild != runningBuild
        else { return nil }
        return installed?["CFBundleShortVersionString"] as? String ?? installedBuild
    }

    /// Reads the Info.plist of the bundle at `bundleURL` from disk, bypassing the
    /// copy `Bundle` cached when the process started.
    public static func installedInfo(bundleURL: URL) -> [String: Any]? {
        let url = bundleURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}
