import Foundation

/// Remembers the highest reading of each usage limit within its reset window,
/// and the last window that finished.
///
/// Providers only report the current window. Right after a 5-hour limit resets
/// it reads close to 0%, which looks like "my usage was not counted"; keeping
/// the previous window's peak lets the UI say how much of it was used.
///
/// A limit is identified by provider and label ("Session", "Weekly",
/// "Gemini 4 Neon"), and a window by the time it resets.
public struct WindowPeakTracker: Codable, Sendable, Equatable {
    public struct CompletedWindow: Codable, Sendable, Equatable {
        /// Highest used percentage seen during the window.
        public let peakPercent: Double
        /// When the window reset.
        public let endedAt: Date
    }

    struct OpenWindow: Codable, Sendable, Equatable {
        var resetsAt: Date
        var peakPercent: Double
    }

    private(set) var open: [String: OpenWindow] = [:]
    private(set) var completed: [String: CompletedWindow] = [:]

    public init() {}

    private static func key(_ provider: ProviderID, _ label: String) -> String {
        "\(provider.rawValue)|\(label)"
    }

    /// Records every limit in the snapshot that has a label and a reset time.
    public mutating func observe(_ snapshot: UsageSnapshot, now: Date = Date()) {
        for window in [snapshot.primary, snapshot.secondary, snapshot.tertiary].compactMap({ $0 }) {
            guard let label = window.label, let resetsAt = window.resetsAt else { continue }
            self.observe(
                provider: snapshot.providerID,
                label: label,
                usedPercent: window.usedPercent,
                resetsAt: resetsAt,
                now: now
            )
        }
    }

    public mutating func observe(
        provider: ProviderID,
        label: String,
        usedPercent: Double,
        resetsAt: Date,
        now: Date = Date()
    ) {
        let key = Self.key(provider, label)
        guard var current = self.open[key] else {
            self.open[key] = OpenWindow(resetsAt: resetsAt, peakPercent: usedPercent)
            return
        }

        // A new window has begun when the reset time moved later and either the
        // old reset time has passed or usage fell. An unused limit's reset time
        // can drift later on every reading ("5 hours from now"); with no usage
        // and no drop, that is still the same window.
        let resetMovedLater = resetsAt.timeIntervalSince(current.resetsAt) > 60
        let oldWindowOver = now >= current.resetsAt.addingTimeInterval(-60)
        let usageFell = usedPercent + 1 < current.peakPercent

        if resetMovedLater, oldWindowOver || usageFell {
            if current.peakPercent > 0 {
                self.completed[key] = CompletedWindow(
                    peakPercent: current.peakPercent,
                    endedAt: min(now, current.resetsAt)
                )
            }
            self.open[key] = OpenWindow(resetsAt: resetsAt, peakPercent: usedPercent)
        } else {
            current.peakPercent = max(current.peakPercent, usedPercent)
            current.resetsAt = resetsAt
            self.open[key] = current
        }
    }

    /// The last finished window of a limit, if it ended within `maxAge`.
    public func lastWindow(
        provider: ProviderID,
        label: String,
        now: Date = Date(),
        maxAge: TimeInterval = 24 * 3600
    ) -> CompletedWindow? {
        guard let window = self.completed[Self.key(provider, label)],
              now.timeIntervalSince(window.endedAt) <= maxAge else { return nil }
        return window
    }
}
