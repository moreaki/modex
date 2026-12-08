import Foundation
import Testing
@testable import ModexCore
@testable import modex

@Test func codexAccountHistoryRequiresAKnownStableProtocol() {
    #expect(!LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "Codex Desktop/0.167.1 (Mac OS)"))
    #expect(!LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "Codex Desktop/0.168.0-alpha.1 (Mac OS)"))
    #expect(!LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "unknown/0.174.0 (Mac OS)"))
    #expect(LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "Codex Desktop/0.168.0 (Mac OS)"))
    #expect(LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "codex_cli_rs/0.174.0 (Mac OS)"))
    #expect(LocalCodexAccountHistoryService.supportsAccountHistory(userAgent: "modex/0.174.0 (Mac OS) unknown (modex; 0.1.10)"))
}

@Test func codexAccountHistoryFiltersBeforeProgressAndReusesCache() async throws {
    try await withScopeFixture { fixture in
        let client = LocalCodexAppServerClient()
        let monitor = ModexMonitor(configuration: fixture.configuration(scoped: false), accountClient: client)
        guard case .success(let all) = await monitor.refresh() else {
            Issue.record("Expected all-local summary")
            return
        }
        #expect(all.localHistoryScope == .allLocal)
        #expect(all.sessionsScanned == 2)
        await monitor.update(configuration: fixture.configuration(scoped: true))

        let progress = ScopeProgress()
        let scoped = await monitor.refresh { await progress.append($0) }
        await client.shutdown()
        guard case .success(let summary) = scoped else {
            Issue.record("Expected account-scoped summary")
            return
        }
        #expect(summary.localHistoryScope == .currentAccount)
        #expect(summary.sessions.map(\.sessionID) == [fixture.allowedID])
        #expect(summary.scanMetrics?.filesSelected == 1)
        #expect(summary.scanMetrics?.cacheHits == 1)
        let snapshots = await progress.snapshots
        #expect(!snapshots.isEmpty)
        #expect(snapshots.allSatisfy { $0.sessions.allSatisfy { $0.sessionID == fixture.allowedID } })
    }
}

@Test(arguments: [ScopeFixture.Mode.oldServer, .apiKey, .pageFailure, .loginChange])
func codexAccountHistoryFailsClosed(mode: ScopeFixture.Mode) async throws {
    try await withScopeFixture(mode: mode) { fixture in
        let client = LocalCodexAppServerClient()
        let monitor = ModexMonitor(configuration: fixture.configuration(scoped: true), accountClient: client)
        let progress = ScopeProgress()
        let result = await monitor.refresh { await progress.append($0) }
        await client.shutdown()
        guard case .success(let summary) = result else {
            Issue.record("Expected a typed unavailable scope")
            return
        }
        #expect(summary.localHistoryScope == .unavailable)
        #expect(summary.sessions.isEmpty)
        #expect(summary.scanMetrics == nil)
        #expect(await progress.snapshots.isEmpty)
    }
}

@Test func codexAccountHistoryIncludeArchivedUsesBothPageSets() async throws {
    try await withScopeFixture { fixture in
        let client = LocalCodexAppServerClient()
        let monitor = ModexMonitor(configuration: fixture.configuration(scoped: true, archived: true), accountClient: client)
        let result = await monitor.refresh()
        await client.shutdown()
        guard case .success(let summary) = result else {
            Issue.record("Expected account-scoped summary")
            return
        }
        #expect(summary.localHistoryScope == .currentAccount)
        #expect(Set(summary.sessions.compactMap(\.sessionID)) == [fixture.allowedID, fixture.archivedID])
    }
}

@Test @MainActor func codexAccountHistoryPreferencePreservesExistingSettings() throws {
    let suite = "modex.history-scope-test.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "includeArchivedSessions")
    defaults.set(42, forKey: "refreshIntervalSeconds")
    let store = ModexSettingsStore(defaults: defaults)
    var settings = store.load()
    #expect(!settings.monitorConfiguration.currentCodexAccountOnly)
    #expect(settings.includeArchivedSessions)
    #expect(settings.refreshIntervalSeconds == 42)
    settings.currentCodexAccountOnly = true
    store.save(settings)
    #expect(store.load() == settings)
    #expect(store.load().monitorConfiguration.currentCodexAccountOnly)
}

@Test func codexAccountHistoryOneShotReportsUnavailableWithoutTokenTotals() async throws {
    try await withScopeFixture(mode: .oldServer) { fixture in
        let command = ModexOneShotCommand(configuration: fixture.configuration(scoped: true))
        let report = try await command.report()
        #expect(report.contains("historyScope.unavailable"))
        #expect(!report.contains("total tokens:"))
    }
}

private actor ScopeProgress {
    var snapshots: [ModexSummary] = []
    func append(_ snapshot: ModexSummary) { snapshots.append(snapshot) }
}

struct ScopeFixture {
    enum Mode: Sendable, CaseIterable {
        case ready, oldServer, apiKey, pageFailure, loginChange
    }

    let root: URL
    let allowedID = "261b6e3a-bf82-47cc-90c9-4a88157825dd"
    let excludedID = "c45a6ec3-cc9a-4e11-8b72-6f6b6a246c7e"
    let archivedID = "1bdfbd50-eb7f-4750-aaf9-45addf2da85b"

    private var executable: URL { root.appendingPathComponent("fixture-app-server") }

    func configuration(scoped: Bool, archived: Bool = false) -> ModexMonitorConfiguration {
        .init(codexHome: root,
              scannerConfiguration: .init(includeArchivedSessions: archived),
              accountRateLimitsExecutablePath: executable.path,
              fetchAccountRateLimits: false,
              currentCodexAccountOnly: scoped)
    }

    func prepare(_ mode: Mode) throws {
        let allowed = try rollout(allowedID, archive: false)
        _ = try rollout(excludedID, archive: false)
        let archived = try rollout(archivedID, archive: true)
        let version = mode == .oldServer ? "0.167.1" : "0.174.0"
        let account = mode == .apiKey ? "apiKey" : "chatgpt"
        let secondPage = mode == .pageFailure
            ? #"printf '{"id":%s,"error":{"code":-32603,"message":"page failed"}}\n' "$id""#
            : #"printf '{"id":%s,"result":{"data":[],"nextCursor":null}}\n' "$id""#
        let switchAccount = mode == .loginChange
            ? #"printf '%s\n' '{"method":"account/updated","params":{"authMode":"chatgpt"}}'"#
            : ":"
        let script = """
        #!/bin/sh
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\\1/')
          case "$line" in
            *'"method":"initialize"'*)
              printf '{"id":%s,"result":{"userAgent":"Codex Desktop/\(version) (Mac OS)","codexHome":"\(root.path)"}}\\n' "$id" ;;
            *'"method":"account/read"'*)
              printf '{"id":%s,"result":{"account":{"type":"\(account)"}}}\\n' "$id" ;;
            *'"method":"thread/list"'*)
              case "$line" in
                *'"currentAccountOnly":true'*) ;;
                *) exit 1 ;;
              esac
              case "$line" in
                *'"archived":true'*)
                  printf '{"id":%s,"result":{"data":[{"id":"\(archivedID)","path":"\(archived.path)"}],"nextCursor":null}}\\n' "$id" ;;
                *'"cursor":"second"'*)
                  \(switchAccount)
                  \(secondPage) ;;
                *)
                  printf '{"id":%s,"result":{"data":[{"id":"\(allowedID)","path":"\(allowed.path)"}],"nextCursor":"second"}}\\n' "$id" ;;
              esac ;;
          esac
        done
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    }

    private func rollout(_ id: String, archive: Bool) throws -> URL {
        let directory = root.appendingPathComponent(archive ? "archived_sessions" : "sessions")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("rollout-\(id).jsonl")
        try "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\"}}\n"
            .write(to: file, atomically: true, encoding: .utf8)
        return file
    }
}

private func withScopeFixture(
    mode: ScopeFixture.Mode = .ready,
    _ body: (ScopeFixture) async throws -> Void
) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let fixture = ScopeFixture(root: directory)
    defer { try? FileManager.default.removeItem(at: directory) }
    try fixture.prepare(mode)
    try await body(fixture)
}
