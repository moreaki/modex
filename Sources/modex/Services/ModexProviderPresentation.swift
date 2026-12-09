import Foundation
import ModexCore

struct ModexProviderField: Identifiable, Sendable {
    let id: String
    let label: String
    let value: String
}

enum ModexProviderPresentation {
    static func conversationTitle(_ observation: AntigravityObservation) -> String {
        observation.title ?? ModexStrings.format("providers.conversation", String(observation.id.uuidString.prefix(8)))
    }

    static func antigravityFields(_ item: AntigravityObservation, now: Date = Date()) -> [ModexProviderField] {
        let context = item.contextUsedPercent.map { percent($0 / 100) }
        let state = item.state.map { stateName($0) }
        return [
            field("providers.workspace", item.workspace),
            field("providers.model", item.model),
            field("providers.effort", item.effort),
            field("providers.state", item.isStale(at: now) ? nil : state),
            field("account.plan", item.plan),
            field("providers.contextUsed", context),
            field("providers.contextCapacity", integer(item.contextCapacity)),
            field("providers.inputTokens", integer(item.inputTokens)),
            field("providers.outputTokens", integer(item.outputTokens)),
            field("providers.lastInput", integer(item.lastInputTokens)),
            field("providers.lastOutput", integer(item.lastOutputTokens)),
            field("providers.lastCacheRead", integer(item.lastCacheReadTokens)),
            field("providers.lastCacheWrite", integer(item.lastCacheWriteTokens)),
            field(item.isStale(at: now) && (item.source == .cli || item.state != nil) ? "providers.lastObserved" : "providers.observed",
                  ModexAccountPresentation.date(item.observedAt)),
        ].compactMap { $0 }
    }

    static func quotaFields(_ item: AntigravityObservation) -> [ModexProviderField] {
        item.quotas.compactMap { quota in
            quotaValue(fraction: quota.remainingFraction, amount: quota.remainingAmount, resetAt: quota.resetAt,
                       disabled: quota.disabled == true).map {
                ModexProviderField(id: "quota/\(quota.id)", label: quota.id, value: $0)
            }
        }
    }

    static func accountQuotaFields(_ snapshot: AntigravityAccountQuota) -> [ModexProviderField] {
        let observed = field("providers.observed", ModexAccountPresentation.date(snapshot.observedAt))
        let quotas = snapshot.buckets.compactMap { bucket in
            let label = [bucket.modelGroup, bucket.limit].compactMap { $0 }.joined(separator: " · ")
            return quotaValue(fraction: bucket.remainingFraction, amount: bucket.remainingAmount,
                              resetAt: bucket.resetAt, disabled: bucket.disabled == true).map {
                ModexProviderField(id: "accountQuota/\(bucket.id)", label: label, value: $0)
            }
        }
        return [observed].compactMap { $0 } + quotas
    }

    static func antigravityQuotaErrorKey(_ error: Error) -> String {
        switch error as? AntigravityQuotaService.QuotaError {
        case .executableUnavailable: "providers.agyMissing"
        case .unsupportedVersion: "providers.agyOld"
        case .timedOut: "providers.agyTimedOut"
        case .commandFailed, .invalidResponse: "providers.agyCheckFailed"
        default: "providers.agyReadFailed"
        }
    }

    private static func quotaValue(fraction: Double?, amount: Double?, resetAt: Date?, disabled: Bool = false) -> String? {
        var parts: [String] = []
        if disabled {
            parts.append(ModexStrings.text("providers.quotaDisabled"))
        } else if let fraction {
            parts.append(ModexStrings.format("providers.quotaLeft", percent(fraction)))
        } else if let amount {
            parts.append(ModexStrings.format("providers.quotaLeft", ModexStrings.decimal(amount, maximumFractionDigits: 2)))
        }
        if let resetAt {
            parts.append(ModexStrings.format("providers.resetAt", ModexAccountPresentation.date(resetAt)))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func geminiFields(_ project: GeminiProjectUsage) -> [ModexProviderField] {
        func tokens(_ value: Int?, _ coverage: Int) -> String? {
            guard let number = integer(value) else { return nil }
            guard coverage < project.requestCount else { return number }
            return ModexStrings.format("providers.coverage", number, coverage, project.requestCount)
        }
        return [
            field("providers.requests", integer(project.requestCount)),
            field("providers.models", project.models.isEmpty ? nil : project.models.joined(separator: ", ")),
            field("column.total.title", tokens(project.totalTokens, project.coverage.totalTokens)),
            field("providers.inputTokens", tokens(project.inputTokens, project.coverage.inputTokens)),
            field("providers.outputTokens", tokens(project.outputTokens, project.coverage.outputTokens)),
            field("providers.cachedTokens", tokens(project.cachedInputTokens, project.coverage.cachedInputTokens)),
            field("providers.thinkingTokens", tokens(project.thinkingTokens, project.coverage.thinkingTokens)),
            field("providers.toolTokens", tokens(project.toolUseTokens, project.coverage.toolUseTokens)),
            field("providers.firstImported", ModexAccountPresentation.date(project.firstObservedAt)),
            field("providers.observed", ModexAccountPresentation.date(project.observedAt)),
        ].compactMap { $0 }
    }

    private static func stateName(_ state: String) -> String {
        switch state {
        case "idle", "working", "tool_use", "reviewing", "authenticating", "initializing", "error", "cancelled", "background":
            return ModexStrings.text("providers.state.\(state)")
        default:
            return ModexStrings.text("overview.contextUnavailable")
        }
    }

    private static func field(_ key: String, _ value: String?) -> ModexProviderField? {
        value.map { ModexProviderField(id: key, label: ModexStrings.text(key), value: $0) }
    }

    private static func integer(_ value: Int?) -> String? {
        value.map { $0.formatted(.number.locale(ModexStrings.localizationLocale)) }
    }

    private static func percent(_ fraction: Double) -> String {
        fraction.formatted(.percent.precision(.fractionLength(0...1)).locale(ModexStrings.localizationLocale))
    }
}
