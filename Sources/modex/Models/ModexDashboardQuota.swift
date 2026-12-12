import Foundation
import ModexCore

enum ModexDashboardProvider: String, CaseIterable, Identifiable, Sendable {
    case codex, google, claude

    var id: Self { self }
    var title: String { ModexStrings.text("dashboard.provider.\(rawValue)") }
}

struct ModexDashboardQuotaGroup: Identifiable, Equatable {
    enum Window: Equatable {
        case fiveHour, weekly, other

        init(minutes: Int?) {
            switch minutes {
            case 300: self = .fiveHour
            case 10_080: self = .weekly
            default: self = .other
            }
        }

        init(antigravityWindow: String?) {
            switch antigravityWindow?.lowercased() {
            case "5h": self = .fiveHour
            case "weekly": self = .weekly
            default: self = .other
            }
        }
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let label: String
        var window: Window = .other
        var percent: Double?
        var amount: Double?
        var resetAt: Date?
        var disabled = false

        var value: String {
            if disabled { return ModexStrings.text("providers.quotaDisabled") }
            if let percent { return ModexStrings.format("overview.limitLeft", Int(percent.rounded())) }
            if let amount {
                return ModexStrings.format("providers.quotaLeft", ModexStrings.decimal(amount, maximumFractionDigits: 2))
            }
            return ModexStrings.text("overview.contextUnavailable")
        }
    }

    let id: String
    let name: String
    let rows: [Row]

    static func codex(_ account: CodexAccountLimits?, fallback: CodexRateLimits?, at date: Date) -> [Self] {
        if let account {
            return account.displayBuckets.compactMap { id, bucket in
                let rows = codexRows(bucket.value, at: date)
                return rows.isEmpty ? nil : Self(id: id, name: bucket.displayName(id: id)
                    ?? ModexStrings.text("account.planLimits"), rows: rows)
            }
        }
        guard let fallback else { return [] }
        let rows = codexRows(fallback, at: date)
        return rows.isEmpty ? [] : [Self(id: "local", name: ModexStrings.text("dashboard.provider.localQuota"), rows: rows)]
    }

    private static func codexRows(_ limits: CodexRateLimits, at date: Date) -> [Row] {
        [limits.primary, limits.secondary].enumerated().compactMap { index, window in
            guard let window, (0...100).contains(window.usedPercent),
                  window.resetsAt.map({ $0 > date }) ?? true else { return nil }
            return Row(id: String(index), label: ModexAccountPresentation.windowTitle(window.windowMinutes),
                       window: Window(minutes: window.windowMinutes), percent: window.leftPercent, resetAt: window.resetsAt)
        }
    }

    static func google(_ quota: AntigravityAccountQuota?, at date: Date) -> [Self] {
        guard let quota else { return [] }
        let buckets = quota.buckets.filter { $0.resetAt.map { $0 > date } ?? true }
        let groups = Dictionary(grouping: buckets, by: \.modelGroup)
        var seen = Set<String?>()
        return buckets.compactMap { bucket in
            guard seen.insert(bucket.modelGroup).inserted, let group = groups[bucket.modelGroup] else { return nil }
            let rows = group.map {
                Row(id: $0.id, label: $0.limit, window: Window(antigravityWindow: $0.window),
                    percent: $0.disabled == true ? nil : $0.remainingFraction.map { $0 * 100 },
                    amount: $0.remainingAmount, resetAt: $0.resetAt, disabled: $0.disabled == true)
            }
            return Self(id: bucket.modelGroup.map { "group/\($0)" } ?? "account",
                        name: bucket.modelGroup ?? ModexStrings.text("providers.quotaHeading"), rows: rows)
        }
    }

    static func claude(_ sample: ClaudeCodeMonitor.Observation?, at date: Date) -> [Self] {
        guard let sample else { return [] }
        let rows = [(300, sample.fiveHour), (10_080, sample.sevenDay)].compactMap { minutes, window -> Row? in
            guard let window, window.isCurrent(at: date) else { return nil }
            return Row(id: String(minutes), label: ModexAccountPresentation.windowTitle(minutes),
                       window: Window(minutes: minutes), percent: window.remainingPercent, resetAt: window.resetAt)
        }
        return rows.isEmpty ? [] : [Self(id: "subscription", name: ModexStrings.text("account.planLimits"), rows: rows)]
    }
}

enum ModexQuotaBand: Equatable {
    case red, yellow, green

    init(remainingPercent: Double) {
        if remainingPercent <= 25 { self = .red }
        else if remainingPercent <= 60 { self = .yellow }
        else { self = .green }
    }
}
