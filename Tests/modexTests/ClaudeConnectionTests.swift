import Foundation
import Testing
@testable import ModexCore
@testable import modex

private actor FakeClaudeConnection {
    private var loggedIn = false
    private var sample: ClaudeCodeMonitor.Observation?
    private(set) var checks: [String] = []

    nonisolated var connection: ModexDashboardProviderState.ClaudeConnection {
        .init(discover: { path in path == "/missing/claude" ? nil : URL(filePath: path.isEmpty ? "/fixture/claude" : path) },
              authenticate: { try await self.authenticate($0) }, readSample: { await self.sample })
    }

    func authenticate(_ executable: URL) throws -> ClaudeCodeMonitor.SignIn {
        checks.append(executable.path)
        return try ClaudeCodeMonitor.decodeSignIn(Data("{\"loggedIn\":\(loggedIn),\"authMethod\":\"\(loggedIn ? "claude.ai" : "none")\"}".utf8),
                                                   status: loggedIn ? 0 : 1)
    }

    func setLoggedIn(_ value: Bool) { loggedIn = value }
    func provideSample(_ value: ClaudeCodeMonitor.Observation?) { sample = value }
}

@MainActor
@Test func claudeVerifiesSignInOnLaunchAndOnReloadWithoutInventingUsage() async throws {
    let fake = FakeClaudeConnection()
    let state = ModexDashboardProviderState(claudeConnection: fake.connection)
    let launch = try #require(state.refreshClaudeConnection(now: 10))
    #expect(state.checkingClaude)
    #expect(state.claudeAuthorizationKey == "dashboard.provider.checkingClaude")
    let duplicate = try #require(state.refreshClaudeConnection(.reload, now: 11))
    await launch.value
    await duplicate.value
    #expect(await fake.checks == ["/fixture/claude"])
    #expect(state.claudeSignIn?.loggedIn == false)
    #expect(state.claudeStatus(at: .now) == .unavailable)
    #expect(!state.claudeSignInFailed)
    #expect(state.claudeSample == nil)
    #expect(state.claudeAuthorizationKey == "dashboard.provider.claudeUnauthorized")
    #expect(state.claudeCaptureKey(at: .now) == "dashboard.provider.claudeSignInNeeded")

    await fake.setLoggedIn(true)
    #expect(state.refreshClaudeConnection(.signIn, now: 12) == nil)
    await state.refreshClaudeConnection(.signIn, now: 16)?.value
    #expect(state.claudeSignIn?.loggedIn == true)
    #expect(state.claudeSample == nil)
    #expect(state.claudeAuthorizationKey == "dashboard.provider.claudeAuthorized")
    #expect(state.claudeStatus(at: .now) == .authorized)
    #expect(state.claudeCaptureKey(at: .now) == "dashboard.provider.claudeWaiting")
    #expect(state.refreshClaudeConnection(.signIn, now: 80) == nil)

    await state.refreshClaudeConnection(.reload, configuredPath: "/custom/claude", now: 81)?.value
    #expect(await fake.checks == ["/fixture/claude", "/fixture/claude", "/custom/claude"])
    await state.refreshClaudeConnection(.automatic, configuredPath: "/missing/claude", now: 82)?.value
    #expect(state.claudeExecutable == nil)
    #expect(state.claudeSignIn == nil)
    #expect(!state.checkingClaude)
    #expect(state.claudeStatus(at: .now) == .missing)
}

@MainActor
@Test func claudeReturnRechecksImmediatelyAfterExternalLogin() async throws {
    let fake = FakeClaudeConnection()
    let state = ModexDashboardProviderState(claudeConnection: fake.connection)
    await state.refreshClaudeConnection()?.value
    await fake.setLoggedIn(true)
    state.refreshClaudeOnReturn(configuredPath: "")
    #expect(state.checkingClaude)
    await state.refreshClaudeConnection()?.value
    #expect(state.claudeSignIn?.loggedIn == true)
    #expect(state.claudeSample == nil)
}

@MainActor
@Test func claudeSignedOutStateDoesNotRepublishAStoredUsageSample() async throws {
    let fake = FakeClaudeConnection()
    let state = ModexDashboardProviderState(claudeConnection: fake.connection)
    let sample = try JSONDecoder().decode(ClaudeCodeMonitor.Observation.self, from: Data(#"""
        {"sessionID":"03085B18-D926-4B55-9C39-551C1C05F225","observedAt":20,"contextUsedPercent":30}
        """#.utf8))
    await fake.provideSample(sample)
    await fake.setLoggedIn(true)
    await state.refreshClaudeConnection(now: 10)?.value
    #expect(state.claudeSample == sample)
    #expect(state.claudeCaptureKey(at: sample.observedAt) == "dashboard.provider.claudeMonitoring")
    #expect(state.claudeStatus(at: sample.observedAt) == .monitoring)
    #expect(state.claudeStatus(at: sample.observedAt.addingTimeInterval(900)) == .stale)
    await fake.setLoggedIn(false)
    await state.refreshClaudeConnection(.reload, now: 11)?.value
    await state.reloadClaudeSample()
    #expect(state.claudeSignIn?.loggedIn == false)
    #expect(state.claudeSample == nil)
}

@MainActor
@Test func desktopActivityDoesNotRequireCodeOrImplyAnAccountPlan() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let contents = folder.appending(path: "Claude.app/Contents")
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let info = ["CFBundleIdentifier": "com.anthropic.claudefordesktop", "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "18.2"]
    try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
    let fake = FakeClaudeConnection()
    let state = ModexDashboardProviderState(claudeConnection: fake.connection)
    await state.reloadClaudeDesktop(in: [folder])
    await state.refreshClaudeConnection(configuredPath: "/missing/claude")?.value
    #expect(state.claudeDesktop?.version == "18.2")
    #expect(state.claudeDesktop?.lastOpened == nil)
    #expect(state.claudeStatus(at: .now) == .desktopOnly)
    #expect(await fake.checks.isEmpty)
    await state.refreshClaudeConnection(.reload, configuredPath: "")?.value
    #expect(state.claudeSignIn?.loggedIn == false)
    #expect(state.claudeStatus(at: .now) == .desktopOnly)
    #expect(state.claudeSample == nil)
    #expect(state.signInHandoff.isEmpty)
    await fake.setLoggedIn(true)
    await state.refreshClaudeConnection(.reload)?.value
    #expect(state.claudeStatus(at: .now) == .authorized)
    await state.reloadClaudeDesktop(in: [])
    #expect(state.claudeDesktop == nil)
    #expect(state.claudeStatus(at: .now) == .authorized)
}

@Test func desktopRunningCheckRequiresTheExactExecutableNotJustItsName() throws {
    let executable = try #require(Bundle.main.executableURL)
    #expect(ModexProviderDesktopDiscovery.isRunning(executable: executable) == true)
    let other = FileManager.default.temporaryDirectory.appending(path: executable.lastPathComponent)
    #expect(ModexProviderDesktopDiscovery.isRunning(executable: other) == false)
}
