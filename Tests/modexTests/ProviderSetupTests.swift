import Foundation
import Testing
@testable import ModexCore
@testable import modex

@Test func antigravitySetupAcceptsOnlyTheExpectedCheckedRelease() throws {
    let digest = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        + "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    let trusted = URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/release/cli.tar.gz")!
    let release = ModexProviderSetup.AntigravityRelease(url: trusted, sha512: digest)
    #expect(release.isSupported)
    for url in ["http://storage.googleapis.com/antigravity-public/antigravity-cli/cli.tar.gz",
                "https://storage.googleapis.com/another-bucket/cli.tar.gz",
                "https://storage.googleapis.com.example.org/antigravity-public/antigravity-cli/cli.tar.gz",
                "https://storage.googleapis.com/antigravity-public/antigravity-cli/install.sh"] {
        #expect(!ModexProviderSetup.AntigravityRelease(url: URL(string: url)!, sha512: digest).isSupported)
    }
    #expect(!ModexProviderSetup.AntigravityRelease(url: trusted, sha512: "incomplete").isSupported)

    let fixture = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try Data("abc".utf8).write(to: fixture)
    try ModexProviderSetup.verifyArchive(fixture, release: release)
    try Data("modified".utf8).write(to: fixture)
    #expect(throws: ModexProviderSetup.Failure.self) {
        try ModexProviderSetup.verifyArchive(fixture, release: release)
    }
}

@Test func signInLauncherPreservesPathsAndUsesOnlyProviderAuthArguments() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: "modex sign-in 'fixture' \(UUID())")
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let executable = folder.appending(path: "fake 'provider' $(false)")
    try Data("#!/bin/sh\nprintf '%s\\n' \"$#\" \"$@\"\n".utf8).write(to: executable)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let cases: [(ModexTerminalLauncher.Mode, String)] = [
        (.interactive, "0\n"), (.signIn, "0\n"),
        (.claudeSignIn, "3\nauth\nlogin\n--claudeai\n"),
        (.claudeConsole, "3\nauth\nlogin\n--console\n")
    ]
    for (mode, expected) in cases {
        let launcher = folder.appending(path: "provider.command")
        let pidFile = folder.appending(path: "provider.pid")
        try Data(ModexTerminalLauncher.script(executable: executable, directory: folder, pidFile: pidFile, mode: mode).utf8)
            .write(to: launcher)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [launcher.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == expected)
        #expect(!files.fileExists(atPath: launcher.path))
        #expect(!files.fileExists(atPath: pidFile.path))
    }
}

@Test func providerTerminalLauncherPrefersITerm2AndFallsBackToTerminal() throws {
    let file = URL(filePath: "/fixture/Modex CLI.command")
    var attempts: [String] = []
    try ModexTerminalLauncher.open(file) { app, url in
        #expect(url == file)
        attempts.append(app)
        return true
    }
    #expect(attempts == ["com.googlecode.iterm2"])

    attempts.removeAll()
    try ModexTerminalLauncher.open(file) { app, url in
        #expect(url == file)
        attempts.append(app)
        return app == "com.apple.Terminal"
    }
    #expect(attempts == ["com.googlecode.iterm2", "com.apple.Terminal"])
    attempts.removeAll()
    try ModexTerminalLauncher.open(file, preferredApp: .terminal) { app, _ in
        attempts.append(app)
        return app == "com.apple.Terminal"
    }
    #expect(attempts == ["com.apple.Terminal"])
    attempts.removeAll()
    try ModexTerminalLauncher.open(file, preferredApp: .terminal) { app, _ in
        attempts.append(app)
        return app == "com.googlecode.iterm2"
    }
    #expect(attempts == ["com.apple.Terminal", "com.googlecode.iterm2"])
    #expect(throws: ModexTerminalLauncher.Failure.self) {
        try ModexTerminalLauncher.open(file) { _, _ in false }
    }
}

@MainActor
@Test func terminalAppPreferenceDefaultsToITerm2AndPersistsAnExplicitSelection() throws {
    let suite = "ModexTerminalAppTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = ModexSettingsStore(defaults: defaults)
    var settings = store.load()
    #expect(settings.terminalApp == .iTerm2)
    settings.terminalApp = .terminal
    settings.refreshIntervalSeconds = 30
    store.save(settings)
    #expect(store.load().terminalApp == .terminal)
    #expect(store.load().refreshIntervalSeconds == 30)
    defaults.set("unsupported", forKey: "terminalApp")
    #expect(store.load().terminalApp == .iTerm2)
}

@Test func installationDeadlineDoesNotResetBetweenPhases() throws {
    let budget = ModexProviderSetup.InstallBudget(start: 100)
    #expect(budget.remaining(at: 100) == 360)
    #expect(budget.remaining(at: 459) == 1)
    #expect(budget.remaining(at: 500) == 0)
    let expired = ModexProviderSetup.InstallBudget(start: ProcessInfo.processInfo.systemUptime - 361)
    #expect(throws: AntigravityQuotaService.QuotaError.timedOut) { try expired.timeout(cappedAt: 125) }
}

@MainActor
@Test func installationWindowCanBeReopenedAndKeepsTheTimeoutResult() async throws {
    let (events, event) = AsyncStream<Void>.makeStream()
    let (release, proceed) = AsyncStream<Void>.makeStream()
    let state = ModexDashboardProviderState(runInstall: { _, _, onPhase in
        await onPhase(.checkingVersion)
        event.yield(())
        for await _ in release { break }
        throw AntigravityQuotaService.QuotaError.timedOut
    }, recoverVersion: { _, _ in nil })
    defer { proceed.finish() }
    state.showInstall(.antigravity)
    #expect(state.setup[.antigravity] == .ready)
    state.install(.antigravity, claudePath: "")
    for await _ in events { break }
    let running = try #require(state.setup[.antigravity])
    if case .installing(.checkingVersion, _) = running {} else { Issue.record("Missing active phase") }

    state.showInstall(.claude)
    #expect(state.installProvider == .antigravity)
    state.showInstall(.antigravity)
    #expect(state.setup[.antigravity] == running)
    proceed.yield(())
    for _ in 0..<100 where state.setup[.antigravity] != .timedOut {
        try await Task.sleep(for: .milliseconds(10))
    }
    state.showInstall(.antigravity)
    #expect(state.setup[.antigravity] == .timedOut)
}

@MainActor
@Test func timeoutWithAWorkingBinaryShowsVerifiedInstallation() async throws {
    let state = ModexDashboardProviderState(runInstall: { _, _, _ in
        throw AntigravityQuotaService.QuotaError.timedOut
    }, recoverVersion: { _, _ in "1.5.27" })
    state.showInstall(.antigravity)
    state.install(.antigravity, claudePath: "")
    for _ in 0..<100 where state.setup[.antigravity] != .verified("1.5.27") {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(state.setup[.antigravity] == .verified("1.5.27"))
}

@Test func quotaSubprocessAlwaysReceivesAHomeDirectory() throws {
    let (defaultOutput, defaultStatus) = try AntigravityQuotaService.readCLI(URL(filePath: "/usr/bin/printenv"),
        arguments: ["HOME"], timeout: 2, maximumBytes: 4096)
    #expect(defaultStatus == 0)
    #expect(String(decoding: defaultOutput, as: UTF8.self).trimmingCharacters(in: .newlines) == NSHomeDirectory())
    let (explicitOutput, explicitStatus) = try AntigravityQuotaService.readCLI(URL(filePath: "/usr/bin/printenv"),
        arguments: ["HOME"], timeout: 2, maximumBytes: 4096, environment: [:])
    #expect(explicitStatus == 0)
    #expect(String(decoding: explicitOutput, as: UTF8.self).trimmingCharacters(in: .newlines) == NSHomeDirectory())
}

@Test func timedOutInstallStopsItsChildProcess() throws {
    let marker = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: marker) }
    #expect(throws: AntigravityQuotaService.QuotaError.timedOut) {
        try AntigravityQuotaService.readCLI(URL(filePath: "/bin/sh"), arguments: ["-c", """
            (/bin/sleep 0.5; /usr/bin/touch "$MODEX_TEST_MARKER") &
            wait
            """], timeout: 0.23, maximumBytes: 4096, environment: ["MODEX_TEST_MARKER": marker.path],
            terminateProcessGroup: true)
    }
    Thread.sleep(forTimeInterval: 0.55)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}
