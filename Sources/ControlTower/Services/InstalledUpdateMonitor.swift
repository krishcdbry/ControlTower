import AppKit
import ControlTowerCore
import Observation

/// Notices when a different build of Control Tower has been installed over the
/// running one (for example by `brew upgrade`) and offers to restart into it.
@MainActor
@Observable
final class InstalledUpdateMonitor {
    static let shared = InstalledUpdateMonitor()

    /// Version installed on disk, when it is not the build that is running.
    private(set) var pendingVersion: String?

    var runningVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    var runningBuild: String? {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String
    }

    func check() {
        let installed = InstalledVersionCheck.installedInfo(bundleURL: Bundle.main.bundleURL)
        let pending = InstalledVersionCheck.pendingVersion(running: Bundle.main.infoDictionary, installed: installed)
        if pending != self.pendingVersion {
            self.pendingVersion = pending
        }
    }

    /// Quits, then opens the installed copy once this process has exited.
    func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        // Wait up to 20 seconds for this process to exit. If it is still running
        // (quit was cancelled), do not start a second copy.
        let script = """
        i=0
        while /bin/kill -0 \(pid) 2>/dev/null && [ $i -lt 100 ]; do /bin/sleep 0.2; i=$((i+1)); done
        /bin/kill -0 \(pid) 2>/dev/null || /usr/bin/open -n "$0"
        """
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script, Bundle.main.bundlePath]
        do {
            try task.run()
        } catch {
            return
        }
        NSApp.terminate(nil)
    }
}
