import Foundation

/// An alert about a usage limit: approaching it, used up, or reset.
public struct UsageAlert: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case warning(threshold: Int)
        case depleted
        case restored
    }

    public let kind: Kind
    public let provider: ProviderID
    /// The limit's label, such as "Session", "Weekly" or "Gemini 4 Neon".
    public let label: String
    public let usedPercent: Double
    public let resetsAt: Date?

    /// Stable per limit and kind, so a newer alert replaces an older one.
    public var identifier: String {
        let kind: String = switch self.kind {
        case let .warning(threshold): "warning-\(threshold)"
        case .depleted: "depleted"
        case .restored: "restored"
        }
        return "\(self.provider.rawValue)|\(self.label)|\(kind)"
    }

    public var title: String {
        let limit = "\(self.provider.displayName) \(self.label)"
        return switch self.kind {
        case let .warning(threshold): "\(limit) at \(threshold)%"
        case .depleted: "\(limit) limit used up"
        case .restored: "\(limit) limit reset"
        }
    }

    public func body(now: Date = Date()) -> String {
        let reset = Self.resetPhrase(self.resetsAt, now: now)
        switch self.kind {
        case .warning:
            let used = "\(Int(self.usedPercent.rounded()))% used"
            return reset.map { "\(used). Resets \($0)." } ?? "\(used)."
        case .depleted:
            return reset.map { "Resets \($0)." } ?? "You have used all of this limit."
        case .restored:
            return "Your full \(self.label) limit is available again."
        }
    }

    /// "in 2h 10m", "in 3d 4h", or nil when the reset time is unknown or past.
    static func resetPhrase(_ date: Date?, now: Date) -> String? {
        guard let date else { return nil }
        let seconds = Int(date.timeIntervalSince(now))
        guard seconds > 0 else { return nil }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 { return "in \(days)d \(hours)h" }
        if hours > 0 { return "in \(hours)h \(minutes)m" }
        return "in \(max(1, minutes))m"
    }
}

/// Which alerts the user wants.
public struct UsageAlertSettings: Sendable, Equatable {
    public var warningThresholds: Set<Int>
    public var depleted: Bool
    public var restored: Bool

    public init(warningThresholds: Set<Int> = [80, 90, 95], depleted: Bool = true, restored: Bool = true) {
        self.warningThresholds = warningThresholds
        self.depleted = depleted
        self.restored = restored
    }
}

/// Decides which usage alerts to send, at most once per limit per reset window.
///
/// - The first reading of a limit only records where it stands, so installing
///   or updating the app does not produce a burst of alerts.
/// - When usage jumps past several thresholds at once, only the highest one is
///   announced.
/// - A new window starts when the reset time moves later and either the old
///   reset time has passed or usage fell; for limits without reset times, when
///   usage drops sharply.
///
/// The state is Codable so it survives restarts.
public struct UsageAlertTracker: Codable, Sendable, Equatable {
    struct LimitState: Codable, Sendable, Equatable {
        var resetsAt: Date?
        var lastPercent: Double
        var firedThresholds: Set<Int>
        var wasDepleted: Bool
        var lastSeen: Date
    }

    /// Every threshold the app offers, enabled or not, so turning one on later
    /// does not announce a crossing that happened earlier in the window.
    static let allThresholds = [80, 90, 95]
    static let depletedPercent = 99.5

    private(set) var limits: [String: LimitState] = [:]

    public init() {}

    public mutating func evaluate(
        _ snapshot: UsageSnapshot,
        settings: UsageAlertSettings,
        now: Date = Date()
    ) -> [UsageAlert] {
        var alerts: [UsageAlert] = []
        for window in [snapshot.primary, snapshot.secondary, snapshot.tertiary].compactMap({ $0 }) {
            alerts += self.evaluate(
                provider: snapshot.providerID,
                label: window.label ?? "Usage",
                usedPercent: window.usedPercent,
                resetsAt: window.resetsAt,
                settings: settings,
                now: now
            )
        }
        // Forget limits that stopped appearing (renamed models, changing labels).
        self.limits = self.limits.filter { now.timeIntervalSince($0.value.lastSeen) < 14 * 86_400 }
        return alerts
    }

    public mutating func evaluate(
        provider: ProviderID,
        label: String,
        usedPercent: Double,
        resetsAt: Date?,
        settings: UsageAlertSettings,
        now: Date = Date()
    ) -> [UsageAlert] {
        let key = "\(provider.rawValue)|\(label)"
        func alert(_ kind: UsageAlert.Kind) -> UsageAlert {
            UsageAlert(kind: kind, provider: provider, label: label, usedPercent: usedPercent, resetsAt: resetsAt)
        }

        guard var state = self.limits[key] else {
            self.limits[key] = LimitState(
                resetsAt: resetsAt,
                lastPercent: usedPercent,
                firedThresholds: Set(Self.allThresholds.filter { Double($0) <= usedPercent }),
                wasDepleted: usedPercent >= Self.depletedPercent,
                lastSeen: now
            )
            return []
        }

        var alerts: [UsageAlert] = []

        let usageFell = usedPercent + 1 < state.lastPercent
        var newWindow = false
        if let resetsAt, let previous = state.resetsAt {
            let movedLater = resetsAt.timeIntervalSince(previous) > 60
            let previousOver = now >= previous.addingTimeInterval(-60)
            newWindow = movedLater && (previousOver || usageFell)
        } else {
            newWindow = usedPercent + 20 < state.lastPercent
        }
        if newWindow {
            if state.wasDepleted, settings.restored {
                alerts.append(alert(.restored))
            }
            state.firedThresholds = []
            state.wasDepleted = false
        }

        if usedPercent >= Self.depletedPercent, !state.wasDepleted {
            state.wasDepleted = true
            if settings.depleted {
                alerts.append(alert(.depleted))
            }
        }
        if !alerts.contains(where: { $0.kind == .depleted }) {
            let crossed = settings.warningThresholds.filter {
                Double($0) <= usedPercent && !state.firedThresholds.contains($0)
            }
            if let highest = crossed.max() {
                alerts.append(alert(.warning(threshold: highest)))
            }
        }
        state.firedThresholds.formUnion(Self.allThresholds.filter { Double($0) <= usedPercent })

        state.lastPercent = usedPercent
        state.resetsAt = resetsAt ?? state.resetsAt
        state.lastSeen = now
        self.limits[key] = state
        return alerts
    }
}

/// When the weekly usage summary is due.
public enum WeeklySummarySchedule {
    /// The ISO week (Monday to Sunday) containing `date`, e.g. "2026-W50".
    public static func weekKey(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        return "\(components.yearForWeekOfYear ?? 0)-W\(components.weekOfYear ?? 0)"
    }

    /// The week to report on if a summary is due: once a week, from Monday
    /// 9:00 local time on (or later in the week if the Mac was asleep).
    public static func dueWeek(now: Date, lastSentWeek: String?, timeZone: TimeZone = .current) -> String? {
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = timeZone
        let week = self.weekKey(for: now, timeZone: timeZone)
        guard week != lastSentWeek else { return nil }
        let weekday = calendar.component(.weekday, from: now) // 2 = Monday
        let hour = calendar.component(.hour, from: now)
        if weekday == 2, hour < 9 { return nil }
        return week
    }

    /// "4.05B tokens, about $4,148 in estimated API cost (Claude 3.9B, Codex 150M)."
    public static func body(totals: TokenTotals, byProvider: [ProviderID: TokenTotals]) -> String {
        let cost = NumberFormatter.localizedString(from: NSNumber(value: Int(totals.costUSD.rounded())), number: .decimal)
        var text = "\(self.compact(totals.totalTokens)) tokens, about $\(cost) in estimated API cost"
        let parts = byProvider
            .filter { $0.value.totalTokens > 0 }
            .sorted { $0.value.totalTokens > $1.value.totalTokens }
            .map { "\($0.key.displayName) \(self.compact($0.value.totalTokens))" }
        if parts.count > 1 {
            text += " (\(parts.joined(separator: ", ")))"
        }
        return text + "."
    }

    static func compact(_ tokens: Int) -> String {
        switch tokens {
        case 1_000_000_000...: String(format: "%.2fB", Double(tokens) / 1_000_000_000)
        case 1_000_000...: String(format: "%.1fM", Double(tokens) / 1_000_000)
        case 1000...: String(format: "%.1fK", Double(tokens) / 1000)
        default: "\(tokens)"
        }
    }
}
