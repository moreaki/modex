import Foundation

/// Presentation stays outside the transport. The app supplies localized labels;
/// core-only clients get stable localization keys, never invented availability.
public struct CodexAccountReportFormatter: Sendable {
    public static let localizationKeys = [
        "account.title", "account.plan", "account.planLimits", "account.creditBalance", "account.unlimitedCredits",
        "account.allowed", "account.blocked", "account.unknown", "account.usageResets", "account.fullReset",
        "account.resetCredit", "account.noExpiry", "account.resetDetailsUnavailable", "account.partialResets",
        "account.spendReached", "account.spendAvailable", "account.quotaReached", "account.workspaceCreditsDepleted",
        "account.workspaceLimitReached", "account.limitReasonUnknown", "account.usageTitle", "account.lifetime",
        "account.peakDaily", "account.longestTurnSeconds", "account.currentStreakDays", "account.longestStreakDays",
        "account.usageSource", "account.dailyTokens", "account.observationTime", "account.spendUsed", "account.spendLimit",
        "account.weeklyLimit", "account.fiveHourLimit", "account.otherLimit", "account.quotaWindow", "account.remainingPercent", "account.resetDate",
        "overview.contextUnavailable",
    ] + planKeys.map { "account.plan.\($0)" }

    private static let planKeys = ["pro", "prolite", "promax", "plus", "free", "go", "business", "enterprise", "edu"]

    public static func planLabelKey(_ type: String?) -> String? {
        guard let type else { return nil }
        let key: String
        switch type {
        case "team", "self_serve_business_prolite", "self_serve_business_usage_based": key = "business"
        case "ent26", "enterprise_cbp_automation", "enterprise_cbp_usage_based": key = "enterprise"
        case "edu_plus", "edu_pro": key = "edu"
        default: key = type
        }
        return planKeys.contains(key) ? "account.plan.\(key)" : nil
    }

    public static func windowLabelKey(_ minutes: Int?) -> String {
        switch minutes {
        case 10_080: return "account.weeklyLimit"
        case 300: return "account.fiveHourLimit"
        case let minutes? where minutes > 0: return "account.otherLimit"
        default: return "account.quotaWindow"
        }
    }

    private let labels: [String: String]
    public init(labels: [String: String] = [:]) { self.labels = labels }
    private func text(_ key: String) -> String { labels[key] ?? key }
    private var unavailable: String { text("overview.contextUnavailable") }
    private func date(_ value: Int?) -> String {
        value.map { Date(timeIntervalSince1970: Double($0)).ISO8601Format() } ?? unavailable
    }

    public func lines(limits: CodexAccountLimits?, usage: CodexAccountUsage?, observedAt: Date?) -> [String] {
        var lines: [String] = []
        func add(_ key: String, _ value: String?) { lines.append("\(text(key)): \(value ?? unavailable)") }
        add("account.title", text(limits?.ordinaryUsageAllowed.map { $0 ? "account.allowed" : "account.blocked" } ?? "account.unknown"))
        if let limits {
            add("account.plan", Self.planLabelKey(limits.planType).map(text))
            let buckets = limits.displayBuckets
            if buckets.isEmpty { add("account.planLimits", nil) }
            for (id, bucket) in buckets {
                lines.append(bucket.displayName(id: id) ?? text("account.planLimits"))
                let windows = [bucket.primary, bucket.secondary].compactMap { $0 }
                if windows.isEmpty { add("account.quotaWindow", nil) }
                for window in windows {
                    let key = Self.windowLabelKey(window.windowDurationMins)
                    let title: String
                    if key == "account.otherLimit", let minutes = window.windowDurationMins {
                        title = labels[key].map { String(format: $0, minutes) } ?? "\(key) (\(minutes))"
                    } else {
                        title = text(key)
                    }
                    let remaining = window.value.map { String($0.leftPercent) } ?? unavailable
                    lines.append("  \(title): \(text("account.remainingPercent")) \(remaining) · \(text("account.resetDate")) \(date(window.resetsAt))")
                }
                if let reason = bucket.reachedReasonKey { lines.append(text(reason)) }
                if let reached = bucket.spendControlReached { lines.append(text(reached ? "account.spendReached" : "account.spendAvailable")) }
                if let spend = bucket.individualLimit {
                    add("account.spendUsed", spend.used)
                    add("account.spendLimit", spend.limit)
                }
                add("account.creditBalance", bucket.credits?.unlimited == true ? text("account.unlimitedCredits") : bucket.credits?.balance)
            }
            add("account.usageResets", limits.rateLimitResetCredits?.availableCount.map(String.init))
            if let credits = limits.rateLimitResetCredits?.availableDetails {
                for credit in credits {
                    let title = text(credit.resetType == "codexRateLimits" ? "account.fullReset" : "account.resetCredit")
                    lines.append("\(title): \(credit.expiresAt == nil ? text("account.noExpiry") : date(credit.expiresAt))")
                }
                if credits.count < (limits.rateLimitResetCredits?.availableCount ?? 0) { lines.append(text("account.partialResets")) }
            } else { lines.append(text("account.resetDetailsUnavailable")) }
        }
        lines.append(text("account.usageTitle"))
        add("account.observationTime", observedAt?.ISO8601Format())
        let summary = usage?.summary
        for (key, value) in [("account.lifetime", summary?.lifetimeTokens), ("account.peakDaily", summary?.peakDailyTokens),
                             ("account.longestTurnSeconds", summary?.longestRunningTurnSec),
                             ("account.currentStreakDays", summary?.currentStreakDays), ("account.longestStreakDays", summary?.longestStreakDays)] {
            add(key, value.map(String.init))
        }
        add("account.dailyTokens", usage?.dailyUsageBuckets == nil ? nil : "")
        for day in usage?.recentDays ?? [] { lines.append("  \(day.startDate): \(day.tokens)") }
        lines.append(text("account.usageSource"))
        return lines
    }
}
