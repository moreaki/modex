import Foundation
import Testing
@testable import ModexCore
@testable import modex

private func decode<T: Decodable>(_ json: String, as type: T.Type = T.self) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
}

@Test func accountQuotaReportUsesServerNamesAndOnlyReportedWindows() throws {
    let account: CodexAccountLimits = try decode(#"""
        {"rateLimits":{"limitId":"codex","primary":{"usedPercent":4,"windowDurationMins":300}},
        "rateLimitsByLimitId":{"codex":{"limitId":"codex","limitName":"Shared ChatGPT and Codex allowance",
        "planType":"promax","primary":{"usedPercent":21,"windowDurationMins":10080,"resetsAt":1784841346}},
        "future":{"primary":{"windowDurationMins":45,"resetsAt":1784844319}}}}
        """#)
    #expect(account.displayBuckets.map(\.id) == ["codex", "future"])
    #expect(account.generalLimits?.sevenDayWindow?.leftPercent == 79)
    #expect(account.generalLimits?.secondary == nil)
    #expect(account.displayBuckets.last?.bucket.primary?.value == nil)
    #expect(account.displayBuckets.last?.bucket.primary?.resetDate != nil)

    let report = CodexAccountReportFormatter(labels: [
        "account.otherLimit": "%d-minute limit", "account.plan.promax": "ChatGPT Pro (Max)",
        "overview.contextUnavailable": "Unavailable",
    ]).lines(limits: account, usage: nil, observedAt: nil).joined(separator: "\n")
    #expect(report.contains("Shared ChatGPT and Codex allowance"))
    #expect(report.contains("ChatGPT Pro (Max)"))
    #expect(report.contains("45-minute limit: account.remainingPercent Unavailable"))
    #expect(!report.contains("account.fiveHourLimit"))

    let legacy: CodexAccountLimits = try decode(#"{"rateLimits":{"primary":{"usedPercent":5,"windowDurationMins":300}}}"#)
    #expect(legacy.displayBuckets.map(\.id) == ["codex"])
    #expect(legacy.generalLimits?.primary?.leftPercent == 95)
}

@Test func quotaNotificationsUpdateTheMatchingBucketAndPreserveResetTimes() throws {
    let account: CodexAccountLimits = try decode(#"""
        {"rateLimits":{"limitId":"codex","primary":{"usedPercent":20,"windowDurationMins":10080}},
         "rateLimitsByLimitId":{"codex":{"limitName":"Account allowance","primary":{"usedPercent":20,"windowDurationMins":10080,"resetsAt":1784841346}},
         "spark":{"limitName":"Spark","primary":{"usedPercent":1,"windowDurationMins":300}}}}
        """#)
    let sparkUpdate: CodexAccountLimits = try decode(#"{"rateLimits":{"limitId":"spark","primary":{"usedPercent":5}}}"#)
    let sparkChanged = account.merging(sparkUpdate)
    #expect(sparkChanged.rateLimits?.limitId == "codex")
    #expect(sparkChanged.rateLimitsByLimitId?["spark"]?.primary?.usedPercent == 5)
    #expect(sparkChanged.rateLimitsByLimitId?["spark"]?.primary?.windowDurationMins == 300)
    #expect(sparkChanged.generalLimits?.primary?.leftPercent == 80)

    let dailyUpdate: CodexAccountLimits = try decode(#"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":12,"windowDurationMins":1440}}}"#)
    let daily = sparkChanged.merging(dailyUpdate)
    #expect(daily.generalLimits?.primary?.windowMinutes == 1440)
    #expect(daily.generalLimits?.primary?.resetsAt == nil)
    #expect(daily.generalBucket?.limitName == "Account allowance")

    let usageUpdate: CodexAccountLimits = try decode(#"{"rateLimits":{"limitId":"codex","primary":{"usedPercent":23}}}"#)
    let usageChanged = account.merging(usageUpdate)
    #expect(usageChanged.generalLimits?.primary?.leftPercent == 77)
    #expect(usageChanged.generalBucket?.primary?.resetsAt == 1_784_841_346)
}

@Test func accountSnapshotWithNoGeneralQuotaSupersedesLocalLogLimits() throws {
    let date = Date()
    let local = CodexRateLimits(primary: CodexRateLimitWindow(usedPercent: 4, windowMinutes: 10_080))
    let account: CodexAccountLimits = try decode(#"{"rateLimitsByLimitId":{"special":{"primary":{"usedPercent":12}}}}"#)
    let summary = ModexSummary(sessions: [], accountRateLimits: local, accountRateLimitsObservedAt: date)
    #expect(summary.latestRateLimits == local)
    var snapshot = CodexMetadataSnapshot()
    snapshot.limits = account
    snapshot.limitsObservedAt = date
    let enriched = summary.enriched(with: snapshot)
    #expect(enriched.latestRateLimits == nil)
    #expect(enriched.latestRateLimitsObservedAt == date)
    #expect(ModexSummary(sessions: [], accountRateLimits: local, accountMetadata: account).latestRateLimits == nil)
    #expect(!ModexSummaryReportFormatter().report(for: enriched).contains("latest 7d limit left"))
}

@Test @MainActor func unavailableIntelligenceModelUsesAnExplicitAdvertisedReplacement() throws {
    let models: [LocalCodexModelCapability] = try decode(#"""
        [{"model":"retired","hidden":true,"upgradeInfo":{"model":"upgrade"}},
         {"model":"upgrade","defaultReasoningEffort":"high","defaultServiceTier":"ultrafast",
          "serviceTiers":[{"id":"ultrafast","name":"Ultrafast","description":""}]},
         {"model":"default-model","isDefault":true}]
        """#)
    let catalog = LocalCodexCapabilities(userAgent: "codex/0.174.0", models: models)
    var settings = ModexAppSettings.default
    settings.intelligence = settings.intelligence.selecting(models[0])
    settings.intelligence.enabled = true
    settings.intelligence.provider = .localCodex
    let menu = ModexMenuModel(settings: settings)
    #expect(!settings.intelligence.isModelUnavailable(in: nil))
    #expect(menu.canRequestAgentInsights)
    menu.intelligenceCapabilities = catalog
    #expect(settings.intelligence.isModelUnavailable(in: catalog))
    #expect(!menu.canRequestAgentInsights)
    #expect(settings.intelligence.normalized(using: catalog) == settings.intelligence)
    #expect(catalog.models.map(\.model) == ["upgrade", "default-model"])
    #expect(catalog.replacementModel(for: "missing")?.model == "default-model")
    let replacement = try #require(catalog.replacementModel(for: "retired"))
    let selected = settings.intelligence.selecting(replacement)
    #expect(selected.model == "upgrade")
    #expect(selected.speed == "ultrafast")
    #expect(selected.reasoningEffort == "high")
    #expect(!selected.isModelUnavailable(in: catalog))
    let arguments = selected.localCodexConfiguration.commandArguments(schemaPath: "/tmp/schema.json", outputPath: "/tmp/result.json")
    #expect(arguments.contains("service_tier=\"ultrafast\""))
}
