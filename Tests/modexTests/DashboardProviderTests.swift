import Foundation
import Testing
@testable import ModexCore
@testable import modex

@Test func dashboardUsesReportedCodexWindowsAndGroups() throws {
    let date = Date(timeIntervalSince1970: 100)
    let weekly = try JSONDecoder().decode(CodexAccountLimits.self, from: Data(#"""
        {"rateLimits":{"limitId":"codex","secondary":{"usedPercent":8,"windowDurationMins":10080,"resetsAt":300}}}
        """#.utf8))
    let weeklyGroups = ModexDashboardQuotaGroup.codex(weekly, fallback: nil, at: date)
    #expect(weeklyGroups.count == 1)
    #expect(weeklyGroups.first?.rows.map(\.percent) == [92])
    #expect(weeklyGroups.first?.rows.map(\.window) == [.weekly])
    #expect(ModexDashboardQuotaGroup.codex(weekly, fallback: nil, at: Date(timeIntervalSince1970: 300)).isEmpty)

    let multiple = try JSONDecoder().decode(CodexAccountLimits.self, from: Data(#"""
        {"rateLimitsByLimitId":{"codex":{
          "primary":{"usedPercent":20,"windowDurationMins":300},
          "secondary":{"usedPercent":50,"windowDurationMins":10080}},
          "another":{"limitName":"Example","primary":{"usedPercent":75,"windowDurationMins":40}},
          "missing":{"primary":{"windowDurationMins":300}}}}
        """#.utf8))
    let groups = ModexDashboardQuotaGroup.codex(multiple, fallback: nil, at: date)
    #expect(groups.map(\.id) == ["codex", "another"])
    #expect(groups.map { $0.rows.map(\.percent) } == [[80, 50], [25]])
    #expect(groups.map { $0.rows.map(\.window) } == [[.fiveHour, .weekly], [.other]])
    #expect(groups.last?.rows.first?.label == ModexAccountPresentation.windowTitle(40))
    #expect(ModexDashboardQuotaGroup.codex(nil, fallback: nil, at: date).isEmpty)
}

@Test func dashboardKeepsNamedGoogleGroupsAndNonPercentageQuotas() throws {
    let date = Date(timeIntervalSince1970: 100)
    let data = Data(#"""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini","buckets":[{"id":"weekly","window":"weekly","remaining_fraction":0.6},
            {"id":"5h","window":"5h","remaining_fraction":0.8}]},
          {"name":"Partner models","buckets":[{"id":"requests","name":"Requests","remaining_amount":0},
            {"id":"disabled","disabled":true},{"id":"expired","remaining_amount":12,"reset_time":"1970-01-01T00:00:01Z"}]}
        ]}}}
        """#.utf8)
    let snapshot = try AntigravityQuotaService.decode(data, observedAt: date)
    let groups = ModexDashboardQuotaGroup.google(snapshot, at: date)
    #expect(groups.map(\.name) == ["Gemini", "Partner models"])
    #expect(groups.first?.rows.first?.percent == 60)
    #expect(groups.first?.rows.map(\.window) == [.weekly, .fiveHour])
    #expect(groups.last?.rows.map(\.id) == ["requests", "disabled"])
    #expect(groups.last?.rows.first?.amount == 0)
    #expect(groups.last?.rows.first?.percent == nil)
    #expect(groups.last?.rows.first?.window == .other)
    #expect(groups.last?.rows.first?.label == "Requests")
    #expect(groups.last?.rows.last?.disabled == true)
}

@Test func dashboardQuotaBandsUseSharedThresholds() {
    #expect(ModexQuotaBand(remainingPercent: 0) == .red)
    #expect(ModexQuotaBand(remainingPercent: 25) == .red)
    #expect(ModexQuotaBand(remainingPercent: 25.1) == .yellow)
    #expect(ModexQuotaBand(remainingPercent: 60) == .yellow)
    #expect(ModexQuotaBand(remainingPercent: 60.1) == .green)
}

@MainActor
@Test func dashboardStyleDefaultsToGrayscaleAndPersistsIndependentlyOfTheme() throws {
    let name = "ModexDashboardTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let store = ModexSettingsStore(defaults: defaults)
    var settings = store.load()
    #expect(settings.dashboardStyle == .grayscale)
    settings.dashboardStyle = .colorful
    settings.colorTheme = .black
    store.save(settings)
    let loaded = store.load()
    #expect(loaded.dashboardStyle == .colorful)
    #expect(loaded.colorTheme == .black)
}

@Test func claudeCapturePersistsOnlySupportedFieldsAndPreservesLastValidSample() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "modex-claude-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let monitor = ClaudeCodeMonitor(directory: directory)
    let now = Date(timeIntervalSince1970: 100)
    let payload = Data(#"""
        {"session_id":"03085B18-D926-4B55-9C39-551C1C05F225","model":{"display_name":"Sonnet"},
         "cwd":"/private/secret-project","transcript_path":"/private/secret-transcript","access_token":"secret-token",
         "context_window":{"used_percentage":32},"rate_limits":{
          "five_hour":{"used_percentage":70,"resets_at":1},
          "seven_day":{"used_percentage":24,"resets_at":220},
          "fable_weekly":{"used_percentage":5,"resets_at":220}}}
        """#.utf8)
    try monitor.capture(payload, at: now)
    let captured = try monitor.latest()
    let sample = try #require(captured)
    #expect(sample.model == "Sonnet")
    #expect(sample.contextUsedPercent == 32)
    #expect(sample.fiveHour == nil)
    #expect(sample.sevenDay?.remainingPercent == 76)
    #expect(ModexDashboardQuotaGroup.claude(sample, at: now).first?.rows.map(\.window) == [.weekly])
    #expect(ModexDashboardQuotaGroup.claude(sample, at: Date(timeIntervalSince1970: 220)).isEmpty)
    #expect(sample.isStale(at: now.addingTimeInterval(900)))
    let saved = try String(contentsOf: directory.appending(path: "status-v1.json"), encoding: .utf8)
    #expect(!saved.contains("secret") && !saved.contains("fable") && !saved.contains("cwd"))
    try monitor.capture(Data(#"{"session_id":"03085B18-D926-4B55-9C39-551C1C05F225","context_window":{"used_percentage":null}}"#.utf8),
                        at: now.addingTimeInterval(1))
    #expect(try monitor.latest() == sample)
    #expect(throws: ClaudeCodeMonitor.InputError.self) {
        try monitor.capture(Data(count: ClaudeCodeMonitor.maximumInputBytes + 1), at: now)
    }
}

@Test func claudeAuthStatusSeparatesSignedOutFromAnInvalidResponse() throws {
    let signedIn = try ClaudeCodeMonitor.decodeSignIn(Data(#"{"loggedIn":true,"authMethod":"claude.ai","email":"ignored"}"#.utf8), status: 0)
    #expect(signedIn.loggedIn)
    #expect(signedIn.method == .subscription)
    let signedOut = try ClaudeCodeMonitor.decodeSignIn(Data(#"{"loggedIn":false,"authMethod":"none"}"#.utf8), status: 1)
    #expect(!signedOut.loggedIn)
    #expect(throws: ClaudeCodeMonitor.InputError.self) {
        try ClaudeCodeMonitor.decodeSignIn(Data(#"{"loggedIn":true}"#.utf8), status: 1)
    }
}

@Test func claudeDesktopDiscoveryRecognizesOnlyInstalledApplicationBundles() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "modex-claude-app-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let system = folder.appending(path: "system/Applications")
    let user = folder.appending(path: "user/Applications")
    let candidates = [system, user]
    #expect(ModexProviderDesktopDiscovery.claude.installation(in: candidates) == nil)

    func install(in directory: URL, id: String, type: String, version: String? = nil) throws {
        let contents = directory.appending(path: "Claude.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        var info = ["CFBundleIdentifier": id, "CFBundlePackageType": type]
        info["CFBundleShortVersionString"] = version
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
    }

    try install(in: system, id: "example.other", type: "APPL")
    try install(in: user, id: "com.anthropic.claudefordesktop", type: "BNDL")
    #expect(ModexProviderDesktopDiscovery.claude.installation(in: candidates) == nil)

    try install(in: user, id: "com.anthropic.claudefordesktop", type: "APPL")
    #expect(ModexProviderDesktopDiscovery.claude.installation(in: candidates) == .init(version: nil))
    try install(in: user, id: "com.anthropic.claudefordesktop", type: "APPL", version: "18.35363.2")
    #expect(ModexProviderDesktopDiscovery.claude.installation(in: candidates)?.version == "18.35363.2")
    try FileManager.default.removeItem(at: user.appending(path: "Claude.app"))
    #expect(ModexProviderDesktopDiscovery.claude.installation(in: candidates) == nil)
}

@Test func providerVersionParsingKeepsPrereleasesAndSkipsInvalidOutput() {
    #expect(ModexCLIVersion.parse("codex-cli 0.174.0-alpha.17\n") == "0.174.0-alpha.17")
    #expect(ModexCLIVersion.parse("2.0.21 (Claude Code)") == "2.0.21")
    #expect(ModexCLIVersion.parse("agy version v1.5.22+build") == "1.5.22+build")
    #expect(ModexCLIVersion.parse("version unavailable\n/Users/local/1.2.3") == nil)
}
