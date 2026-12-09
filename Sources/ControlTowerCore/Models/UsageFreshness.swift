import Foundation

/// Whether a provider's usage reading still reflects the present.
///
/// The app keeps the last good reading when a refresh fails, which is better
/// than showing nothing, but it must not look live: the reading is marked out
/// of date when the latest refresh failed or it is older than expected, and a
/// limit whose reset time has passed no longer counts toward current usage.
public enum UsageFreshness: Equatable, Sendable {
    case live
    /// Shown as of `since`; `reason` is the latest refresh error, if any.
    case outOfDate(since: Date, reason: String?)

    public var isLive: Bool { self == .live }

    /// How old a reading may get before it is out of date: two and a half
    /// refresh intervals (one missed refresh is normal), and never under 10 minutes.
    public static func staleAfter(refreshInterval: TimeInterval) -> TimeInterval {
        max(10 * 60, refreshInterval * 2.5)
    }
}

extension UsageSnapshot {
    public func freshness(now: Date = Date(), refreshError: String?, staleAfter: TimeInterval) -> UsageFreshness {
        if refreshError != nil || now.timeIntervalSince(self.updatedAt) > staleAfter {
            return .outOfDate(since: self.updatedAt, reason: refreshError)
        }
        return .live
    }

    /// The highest usage among limits that have not reset since this reading;
    /// nil when there are none left.
    public func currentHighestUsagePercent(now: Date = Date()) -> Double? {
        [self.primary, self.secondary, self.tertiary]
            .compactMap { $0 }
            .filter { !$0.hasReset(asOf: now) }
            .map(\.usedPercent)
            .max()
    }
}

extension RateWindow {
    /// True once the limit's reset time has passed: the reading predates the reset.
    public func hasReset(asOf now: Date = Date()) -> Bool {
        self.resetsAt.map { $0 <= now } ?? false
    }
}

public enum UsageAge {
    /// "just now", "4 min ago", "2 h ago", "yesterday", "3 days ago".
    public static func describe(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(Int(seconds / 60)) min ago"
        case ..<86_400: return "\(Int(seconds / 3600)) h ago"
        case ..<(2 * 86_400): return "yesterday"
        default: return "\(Int(seconds / 86_400)) days ago"
        }
    }
}
