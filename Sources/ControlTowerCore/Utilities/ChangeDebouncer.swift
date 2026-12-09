import Foundation

/// Decides when to act on a burst of change events: once no new event has
/// arrived for `quietPeriod`, but never later than `maxDelay` after the first
/// event still waiting, so a steady stream of events cannot postpone the update
/// forever.
///
/// Times are seconds on a monotonic clock, such as `ProcessInfo.systemUptime`.
public struct ChangeDebouncer: Sendable {
    public let quietPeriod: TimeInterval
    public let maxDelay: TimeInterval?
    private var firstPendingEvent: TimeInterval?

    /// `maxDelay` nil waits for quiet however long that takes.
    public init(quietPeriod: TimeInterval, maxDelay: TimeInterval?) {
        self.quietPeriod = quietPeriod
        self.maxDelay = maxDelay
    }

    public var hasPendingEvents: Bool { firstPendingEvent != nil }

    /// Records an event and returns when to act on it and any still waiting.
    public mutating func eventOccurred(at now: TimeInterval) -> TimeInterval {
        let first = firstPendingEvent ?? now
        firstPendingEvent = first
        let afterQuiet = now + quietPeriod
        guard let maxDelay else { return afterQuiet }
        return min(afterQuiet, first + maxDelay)
    }

    /// Call when acting on the waiting events.
    public mutating func didFire() {
        firstPendingEvent = nil
    }
}
