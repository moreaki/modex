import Foundation

public struct CodexAccountLimits: Decodable, Equatable, Sendable {
    public var accountId: String?
    public var ordinaryUsageAllowed: Bool?
    public var rateLimits: Bucket?
    public var rateLimitsByLimitId: [String: Bucket]?
    public var rateLimitResetCredits: ResetCredits?

    public struct ResetCredits: Decodable, Equatable, Sendable {
        public let availableCount: Int?
        public let credits: [ResetCredit]?
        public var availableDetails: [ResetCredit]? {
            credits?.filter { $0.status == "available" }.sorted {
                ($0.expiresAt ?? .max, $0.id) < ($1.expiresAt ?? .max, $1.id)
            }
        }

        fileprivate func merging(_ update: Self) -> Self {
            // A count-only notification must not erase details, unless the count
            // changed and those rows can no longer be considered current.
            Self(availableCount: update.availableCount ?? availableCount,
                 credits: update.credits ?? ((update.availableCount == nil || update.availableCount == availableCount) ? credits : nil))
        }
    }
    public struct ResetCredit: Decodable, Equatable, Sendable, Identifiable {
        public let id: String
        public let resetType: String
        public let status: String
        public let grantedAt: Int?
        public let expiresAt: Int?
        public let title: String?
        public let description: String?
    }

    /// The named buckets and the legacy response can overlap. The indexed view
    /// is authoritative for a matching ID, and unrelated pools remain separate.
    public var displayBuckets: [(id: String, bucket: Bucket)] {
        var buckets = rateLimitsByLimitId ?? [:]
        if let rateLimits {
            let id = rateLimits.displayID
            if buckets[id] == nil { buckets[id] = rateLimits }
        }
        return buckets.sorted { ($0.key == "codex" ? 0 : 1, $0.key) < ($1.key == "codex" ? 0 : 1, $1.key) }
            .map { (id: $0.key, bucket: $0.value) }
    }

    public var generalBucket: Bucket? {
        if let bucket = rateLimitsByLimitId?["codex"] { return bucket }
        guard let bucket = rateLimits, bucket.value.isGeneralAccountLimit else { return nil }
        return bucket
    }

    public var planType: String? {
        generalBucket?.planType ?? rateLimits?.planType ?? displayBuckets.lazy.compactMap { $0.bucket.planType }.first
    }

    public struct Credits: Decodable, Equatable, Sendable {
        public let balance: String?
        public let hasCredits: Bool?
        public let unlimited: Bool?
    }
    public struct SpendControl: Decodable, Equatable, Sendable {
        public let limit: String?
        public let used: String?
        public let remainingPercent: Int?
        public let resetsAt: Int?
    }
    public struct Window: Decodable, Equatable, Sendable {
        public let usedPercent: Double?
        public let windowDurationMins: Int?
        public let resetsAt: Int?
        public var resetDate: Date? { resetsAt.map { Date(timeIntervalSince1970: Double($0)) } }
        public var value: CodexRateLimitWindow? {
            usedPercent.map { CodexRateLimitWindow(usedPercent: $0, windowMinutes: windowDurationMins, resetsAt: resetDate) }
        }

        fileprivate func merging(_ update: Self?) -> Self {
            guard let update else { return self }
            // A changed duration identifies a different window. Do not reuse its
            // old remaining percentage or reset time.
            if let previous = windowDurationMins, let next = update.windowDurationMins, previous != next {
                return update
            }
            return Self(usedPercent: update.usedPercent ?? usedPercent,
                windowDurationMins: update.windowDurationMins ?? windowDurationMins,
                resetsAt: update.resetsAt ?? resetsAt)
        }
    }
    public struct Bucket: Decodable, Equatable, Sendable {
        public var limitId: String?
        public var limitName: String?
        public var planType: String?
        public var primary: Window?
        public var secondary: Window?
        public var rateLimitReachedType: String?
        public var normalModelSlug: String?
        public var spendControlReached: Bool?
        public var individualLimit: SpendControl?
        public var credits: Credits?

        fileprivate var displayID: String { limitId ?? (value.isGeneralAccountLimit ? "codex" : limitName ?? "") }

        public func displayName(id: String) -> String? {
            let name = limitName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let name, !name.isEmpty { return name }
            return id == "codex" || id.isEmpty ? nil : id
        }
        public var reachedReasonKey: String? {
            guard let rateLimitReachedType else { return nil }
            switch rateLimitReachedType {
            case "rate_limit_reached": return "account.quotaReached"
            case "workspace_owner_credits_depleted", "workspace_member_credits_depleted": return "account.workspaceCreditsDepleted"
            case "workspace_owner_usage_limit_reached", "workspace_member_usage_limit_reached": return "account.workspaceLimitReached"
            default: return "account.limitReasonUnknown"
            }
        }
        public var value: CodexRateLimits {
            CodexRateLimits(primary: primary?.value, secondary: secondary?.value, limitID: limitId,
                           limitName: limitName, planType: planType, reachedType: rateLimitReachedType)
        }
        fileprivate func merging(_ update: Self) -> Self {
            var result = self
            result.limitId = update.limitId ?? limitId
            result.limitName = update.limitName ?? limitName
            result.planType = update.planType ?? planType
            result.primary = primary?.merging(update.primary) ?? update.primary
            result.secondary = secondary?.merging(update.secondary) ?? update.secondary
            result.rateLimitReachedType = update.rateLimitReachedType ?? rateLimitReachedType
            result.normalModelSlug = update.normalModelSlug ?? normalModelSlug
            result.spendControlReached = update.spendControlReached ?? spendControlReached
            result.individualLimit = update.individualLimit ?? individualLimit
            result.credits = update.credits ?? credits
            return result
        }
    }
    public var generalLimits: CodexRateLimits? {
        guard let limits = generalBucket?.value, limits.primary != nil || limits.secondary != nil else { return nil }
        return limits
    }
    /// Notifications are patches, not full reads. Explicit false is authoritative;
    /// absent/null values never imply recovery or erase known metadata.
    public func merging(_ update: Self) -> Self {
        if let old = accountId, let new = update.accountId, old != new { return update }
        var result = self
        result.accountId = update.accountId ?? accountId
        result.ordinaryUsageAllowed = update.ordinaryUsageAllowed ?? ordinaryUsageAllowed
        if let updateCredits = update.rateLimitResetCredits {
            result.rateLimitResetCredits = rateLimitResetCredits?.merging(updateCredits) ?? updateCredits
        }
        if let bucket = update.rateLimits {
            let legacyID = rateLimits?.displayID ?? "codex"
            let id = bucket.limitId ?? (bucket.limitName == nil ? legacyID : bucket.displayID)
            if rateLimits == nil || id == legacyID {
                result.rateLimits = rateLimits?.merging(bucket) ?? bucket
            }
            if result.rateLimitsByLimitId?[id] != nil || id != legacyID {
                let merged = result.rateLimitsByLimitId?[id]?.merging(bucket) ?? bucket
                if result.rateLimitsByLimitId == nil { result.rateLimitsByLimitId = [:] }
                result.rateLimitsByLimitId?[id] = merged
            }
        }
        for (key, bucket) in update.rateLimitsByLimitId ?? [:] {
            if result.rateLimitsByLimitId == nil { result.rateLimitsByLimitId = [:] }
            let merged = result.rateLimitsByLimitId?[key]?.merging(bucket) ?? bucket
            result.rateLimitsByLimitId?[key] = merged
        }
        return result
    }
}

public struct CodexAccountUsage: Decodable, Equatable, Sendable {
    public struct Summary: Decodable, Equatable, Sendable {
        public let lifetimeTokens: Int?
        public let peakDailyTokens: Int?
        public let longestRunningTurnSec: Int?
        public let currentStreakDays: Int?
        public let longestStreakDays: Int?
    }
    public struct Day: Decodable, Equatable, Sendable {
        public let startDate: String
        public let tokens: Int
    }
    public let summary: Summary?
    public let dailyUsageBuckets: [Day]?
    /// Only real reported buckets, never interpolated missing dates.
    public var recentDays: [Day] {
        Array((dailyUsageBuckets ?? []).filter { $0.tokens >= 0 }.sorted { $0.startDate < $1.startDate }.suffix(14))
    }
    /// The UI shows reported entries, not a continuous calendar week.
    public var displayedDays: [Day] { Array(recentDays.suffix(7)) }

    public var displayedDaysTotal: Int? {
        let days = displayedDays
        guard !days.isEmpty else { return nil }
        var total = 0
        for day in days {
            let sum = total.addingReportingOverflow(day.tokens)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        return total
    }
}
