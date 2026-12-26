import Combine
import Foundation
import ModexCore

@MainActor
final class ModexDashboardProviderState: ObservableObject {
    typealias InstallRunner = @Sendable (ModexProviderSetup, ModexProviderSetup.InstallBudget,
        @escaping @MainActor @Sendable (ModexProviderSetup.InstallPhase) -> Void) async throws -> String

    enum SetupState: Equatable {
        case ready
        case installing(ModexProviderSetup.InstallPhase, ModexProviderSetup.InstallBudget)
        case verified(String), installFailed, verificationFailed, timedOut, checkingAfterTimeout

        var isInstalling: Bool { if case .installing = self { true } else { false } }
        var busy: Bool { isInstalling || self == .checkingAfterTimeout }
    }

    enum SignInHandoff: Equatable { case opening, active, ended, failed }

    enum ConnectionCheckTrigger { case automatic, reload, signIn }

    struct GoogleConnection: Sendable {
        let discover: @Sendable () async -> URL?
        let fetch: @Sendable (URL) async throws -> AntigravityAccountQuota

        static let local = Self(discover: {
            await Task.detached(priority: .utility) { AntigravityQuotaService.discoverExecutable() }.value
        }, fetch: { try await AntigravityQuotaService(executableURL: $0).fetch() })
    }

    struct ClaudeConnection: Sendable {
        let discover: @Sendable (String) async -> URL?
        let authenticate: @Sendable (URL) async throws -> ClaudeCodeMonitor.SignIn
        let readSample: @Sendable () async throws -> ClaudeCodeMonitor.Observation?

        static let local = Self(discover: { path in
            await Task.detached(priority: .utility) { ClaudeCodeMonitor.discoverExecutable(configuredPath: path) }.value
        }, authenticate: { try await ClaudeCodeMonitor.checkSignIn(executable: $0) }, readSample: {
            try await Task.detached(priority: .utility) { try ModexProviderCommand.claude.latest() }.value
        })
    }

    @Published private(set) var setup: [ModexProviderSetup: SetupState] = [:]
    @Published private(set) var signInHandoff: [ModexProviderSetup: SignInHandoff] = [:]
    @Published private(set) var installProvider: ModexProviderSetup?
    @Published private(set) var googleExecutable: URL?
    @Published private(set) var googleDesktopDetected = false
    @Published private(set) var googleQuota: AntigravityAccountQuota?
    @Published private(set) var googleQuotaErrorKey: String?
    @Published private(set) var checkingGoogle = false
    @Published private(set) var desktopCount: Int?
    @Published private(set) var geminiProjectCount: Int?
    @Published private(set) var claudeDesktop: ModexProviderDesktopDiscovery.ClaudeDesktop?
    var claudeDesktopDetected: Bool { claudeDesktop != nil }
    @Published private(set) var claudeExecutable: URL?
    @Published private(set) var claudeSample: ClaudeCodeMonitor.Observation?
    @Published private(set) var claudeSignIn: ClaudeCodeMonitor.SignIn?
    @Published private(set) var claudeSignInFailed = false
    @Published private(set) var claudeReadFailed = false
    @Published private(set) var checkingClaude = false

    var claudeAuthorizationKey: String {
        if claudeSignIn?.loggedIn != true {
            switch signInHandoff[.claude] {
            case .opening: return "providers.setup.openingTerminal"
            case .active: return "dashboard.provider.claudeAuthorizationPending"
            case .failed where !checkingClaude: return "providers.setup.terminalFailed"
            case .failed, .ended, nil: break
            }
        }
        if checkingClaude && claudeSignIn == nil { return "dashboard.provider.checkingClaude" }
        if claudeExecutable == nil { return "dashboard.provider.claudeMissing" }
        if claudeSignInFailed { return "dashboard.provider.claudeAuthorizationCheckFailed" }
        if let claudeSignIn {
            return claudeSignIn.loggedIn ? "dashboard.provider.claudeAuthorized" : "dashboard.provider.claudeUnauthorized"
        }
        return "dashboard.provider.signInUnchecked"
    }

    func claudeCaptureKey(at date: Date) -> String {
        if claudeReadFailed { return "dashboard.provider.failed" }
        if let claudeSample {
            return claudeSample.isStale(at: date) ? "dashboard.provider.stale" : "dashboard.provider.claudeMonitoring"
        }
        return claudeSignIn?.loggedIn == true ? "dashboard.provider.claudeWaiting" : "dashboard.provider.claudeSignInNeeded"
    }

    enum ClaudeStatus: Equatable {
        case missing, desktopOnly, checking, pending, unavailable, authorized, monitoring, stale, failed

        var labelKey: String {
            switch self {
            case .missing: "dashboard.provider.claudeMissing"
            case .desktopOnly: "dashboard.provider.claudeDesktopOnly"
            case .checking: "dashboard.provider.checkingClaude"
            case .pending: "dashboard.provider.claudeAuthorizationPending"
            case .unavailable: "dashboard.provider.claudeUnauthorized"
            case .authorized: "dashboard.provider.claudeAuthorized"
            case .monitoring: "dashboard.provider.claudeMonitoring"
            case .stale: "dashboard.provider.stale"
            case .failed: "dashboard.provider.failed"
            }
        }
    }

    func claudeStatus(at date: Date) -> ClaudeStatus {
        if claudeSignIn?.loggedIn != true {
            switch signInHandoff[.claude] {
            case .opening, .active: return .pending
            case .failed: return .failed
            case .ended, nil: break
            }
        }
        if claudeReadFailed || claudeSignInFailed { return claudeSample == nil ? .failed : .stale }
        if let claudeSample { return claudeSample.isStale(at: date) ? .stale : .monitoring }
        if claudeSignIn?.loggedIn == true { return .authorized }
        if claudeDesktopDetected { return .desktopOnly }
        if checkingClaude && claudeSignIn == nil { return .checking }
        return claudeExecutable == nil ? .missing : .unavailable
    }

    private var googleTask: Task<Void, Never>?
    private var lastGoogleCheck: TimeInterval?
    private var claudeTask: Task<Void, Never>?
    private var lastClaudeCheck: TimeInterval?
    private var claudePath = ""
    private var setupTasks: [ModexProviderSetup: Task<Void, Never>] = [:]
    private var signInTasks: [ModexProviderSetup: Task<Void, Never>] = [:]
    private var claudeSampleCutoff = Date.distantPast
    private var refreshGeneration = 0
    private var claudeDesktopRefreshGeneration = 0
    private var claudeReadGeneration = 0
    private let runInstall: InstallRunner
    private let recoverVersion: @Sendable (ModexProviderSetup, String) async -> String?
    private let googleConnection: GoogleConnection
    private let claudeConnection: ClaudeConnection

    init(runInstall: @escaping InstallRunner = { provider, budget, onPhase in
        try await provider.install(budget: budget, onPhase: onPhase)
    }, recoverVersion: @escaping @Sendable (ModexProviderSetup, String) async -> String? = { provider, path in
        await provider.installedVersionAfterTimeout(claudePath: path)
    }, googleConnection: GoogleConnection = .local, claudeConnection: ClaudeConnection = .local) {
        self.runInstall = runInstall
        self.recoverVersion = recoverVersion
        self.googleConnection = googleConnection
        self.claudeConnection = claudeConnection
    }

    deinit {
        googleTask?.cancel()
        claudeTask?.cancel()
        for task in setupTasks.values { task.cancel() }
        for task in signInTasks.values { task.cancel() }
    }

    func showInstall(_ provider: ModexProviderSetup) {
        guard !setup.values.contains(where: \.busy) || installProvider == provider else { return }
        installProvider = provider
        if setup[provider] == nil && executable(for: provider) == nil { setup[provider] = .ready }
    }

    func install(_ provider: ModexProviderSetup, claudePath: String) {
        guard setupTasks[provider] == nil, executable(for: provider) == nil,
              !setup.values.contains(where: \.busy),
              provider != .claude || claudePath.isEmpty else { return }
        installProvider = provider
        let budget = ModexProviderSetup.InstallBudget()
        setup[provider] = .installing(.downloading, budget)
        setupTasks[provider] = Task { [weak self, runInstall, recoverVersion] in
            let state: SetupState
            do {
                state = .verified(try await runInstall(provider, budget) { [weak self] phase in
                    self?.setup[provider] = .installing(phase, budget)
                })
            }
            catch AntigravityQuotaService.QuotaError.timedOut {
                self?.setup[provider] = .checkingAfterTimeout
                state = await recoverVersion(provider, claudePath).map(SetupState.verified) ?? .timedOut
            }
            catch ModexProviderSetup.Failure.verification { state = .verificationFailed }
            catch { state = .installFailed }
            guard let self, !Task.isCancelled else { return }
            setupTasks[provider] = nil
            setup[provider] = state
            await reload(claudePath: claudePath, forceProviderChecks: true)
        }
    }

    func openSignIn(_ provider: ModexProviderSetup, preferredApp: ModexTerminalApp,
                    claudeLogin: ModexProviderSetup.ClaudeLogin = .subscription) {
        guard setupTasks[provider] == nil, signInTasks[provider] == nil, let executable = executable(for: provider) else { return }
        signInHandoff[provider] = .opening
        signInTasks[provider] = Task { [weak self] in
            do {
                let session = try await provider.openSignIn(executable: executable, preferredApp: preferredApp, claudeLogin: claudeLogin)
                self?.signInHandoff[provider] = .active
                let retryUntil = ProcessInfo.processInfo.systemUptime + 180
                while session.isActive {
                    if ProcessInfo.processInfo.systemUptime < retryUntil {
                        if provider == .antigravity { self?.refreshGoogleConnection(.signIn) }
                        else { self?.refreshClaudeConnection(.signIn) }
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                guard let self, !Task.isCancelled else { return }
                signInHandoff[provider] = .ended
                signInTasks[provider] = nil
                if provider == .antigravity {
                    await googleTask?.value
                    if !googleQuotaVerified { refreshGoogleConnection(.reload) }
                } else {
                    await claudeTask?.value
                    if claudeSignIn?.loggedIn != true { checkClaudeSignIn() }
                }
            } catch {
                guard let self, !Task.isCancelled else { return }
                signInHandoff[provider] = .failed
                signInTasks[provider] = nil
            }
        }
    }

    func executable(for provider: ModexProviderSetup) -> URL? {
        provider == .antigravity ? googleExecutable : claudeExecutable
    }

    func reload(claudePath: String, forceProviderChecks: Bool = false) async {
        if forceProviderChecks {
            refreshGoogleConnection(.reload)
            refreshClaudeConnection(.reload, configuredPath: claudePath)
        } else {
            refreshGoogleOnReturn()
            refreshClaudeOnReturn(configuredPath: claudePath)
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        await reloadClaudeDesktop()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        let readings = await Task.detached(priority: .utility) {
            let desktop = (try? ModexProviderCommand.antigravity.observations(for: .desktop))?.count
            let gemini = (try? ModexProviderCommand.gemini.snapshots())?.count
            let installed = ["/Applications/Antigravity.app",
                             FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Antigravity.app").path]
                .contains(where: FileManager.default.fileExists(atPath:))
            let cliActivity = (try? ModexProviderCommand.antigravity.observations(for: .cli))?.isEmpty == false
            return (desktop, gemini, installed || cliActivity)
        }.value
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        desktopCount = readings.0
        geminiProjectCount = readings.1
        googleDesktopDetected = readings.2 || (readings.0 ?? 0) > 0
        await reloadClaudeSample()
    }

    func reloadClaudeDesktop(in directories: [URL] = ModexProviderDesktopDiscovery.applicationDirectories) async {
        claudeDesktopRefreshGeneration += 1
        let generation = claudeDesktopRefreshGeneration
        let detected = await Task.detached(priority: .utility) {
            ModexProviderDesktopDiscovery.claudeDesktop(in: directories)
        }.value
        guard !Task.isCancelled, generation == claudeDesktopRefreshGeneration else { return }
        if claudeDesktop != detected { claudeDesktop = detected }
    }

    func monitorClaudeWhileVisible() async {
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            await reloadClaudeDesktop()
            await reloadClaudeSample()
        }
    }

    func reloadClaudeSample() async {
        claudeReadGeneration += 1
        let generation = claudeReadGeneration
        let result: Result<ClaudeCodeMonitor.Observation?, Error>
        do { result = .success(try await claudeConnection.readSample()) }
        catch { result = .failure(error) }
        guard !Task.isCancelled, generation == claudeReadGeneration else { return }
        switch result {
        case .success(let sample):
            claudeReadFailed = false
            claudeSample = claudeSignIn?.loggedIn == false ? nil : sample.flatMap { $0.observedAt > claudeSampleCutoff ? $0 : nil }
        case .failure:
            claudeReadFailed = true
        }
    }

    func checkGoogleQuota() {
        refreshGoogleConnection(.reload)
    }

    func refreshGoogleOnReturn() {
        refreshGoogleConnection(signInHandoff[.antigravity] == .active && !googleQuotaVerified ? .signIn : .automatic)
    }

    @discardableResult
    func refreshGoogleConnection(_ trigger: ConnectionCheckTrigger = .automatic,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Task<Void, Never>? {
        if let googleTask { return googleTask }
        if trigger == .signIn && googleQuotaVerified { return nil }
        let interval: TimeInterval = trigger == .signIn ? 6 : (googleQuotaVerified ? 900 : 30)
        if trigger != .reload, let lastGoogleCheck, now - lastGoogleCheck < interval { return nil }
        lastGoogleCheck = now
        checkingGoogle = true
        let task = Task { [weak self, googleConnection] in
            let executable = await googleConnection.discover()
            guard !Task.isCancelled, self != nil else { return }
            if self?.googleExecutable != executable {
                self?.googleExecutable = executable
                self?.googleQuota = nil
                self?.googleQuotaErrorKey = nil
            }
            guard let executable else {
                self?.checkingGoogle = false
                self?.googleTask = nil
                return
            }
            let result: Result<AntigravityAccountQuota, Error>
            do { result = .success(try await googleConnection.fetch(executable)) }
            catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            checkingGoogle = false
            googleTask = nil
            switch result {
            case .success(let snapshot):
                googleQuota = snapshot
                googleQuotaErrorKey = nil
            case .failure(let error):
                googleQuotaErrorKey = ModexProviderPresentation.antigravityQuotaErrorKey(error)
            }
        }
        googleTask = task
        return task
    }

    var googleQuotaVerified: Bool { googleQuotaErrorKey == nil && googleQuota?.buckets.isEmpty == false }

    func checkClaudeSignIn() {
        refreshClaudeConnection(.reload)
    }

    func refreshClaudeOnReturn(configuredPath: String) {
        let needsVerification = claudeSignIn?.loggedIn != true && claudeExecutable != nil
        refreshClaudeConnection(needsVerification ? .reload : .automatic, configuredPath: configuredPath)
    }

    @discardableResult
    func refreshClaudeConnection(_ trigger: ConnectionCheckTrigger = .automatic, configuredPath: String? = nil,
                                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Task<Void, Never>? {
        if let configuredPath, configuredPath != claudePath {
            claudeTask?.cancel()
            claudeTask = nil
            if claudeExecutable != nil { invalidateClaudeSample() }
            claudePath = configuredPath
            claudeExecutable = nil
            claudeSignIn = nil
            claudeSignInFailed = false
            lastClaudeCheck = nil
        }
        if let claudeTask { return claudeTask }
        let signedIn = claudeSignIn?.loggedIn == true && !claudeSignInFailed
        if trigger == .signIn && signedIn { return nil }
        let interval: TimeInterval = trigger == .signIn ? 6 : (signedIn ? 900 : 30)
        if trigger != .reload, let lastClaudeCheck, now - lastClaudeCheck < interval { return nil }
        lastClaudeCheck = now
        checkingClaude = true
        let path = claudePath
        let task = Task { [weak self, claudeConnection] in
            let executable = await claudeConnection.discover(path)
            guard !Task.isCancelled, self != nil else { return }
            if self?.claudeExecutable != executable {
                if self?.claudeExecutable != nil { self?.invalidateClaudeSample() }
                self?.claudeExecutable = executable
                self?.claudeSignIn = nil
                self?.claudeSignInFailed = false
            }
            guard let executable else {
                self?.checkingClaude = false
                self?.claudeTask = nil
                return
            }
            let result: ClaudeCodeMonitor.SignIn?
            do { result = try await claudeConnection.authenticate(executable) }
            catch { result = nil }
            guard !Task.isCancelled, let self else { return }
            if (result?.loggedIn == false && claudeSignIn?.loggedIn != false)
                || (claudeSignIn?.loggedIn == true && result?.loggedIn == true && claudeSignIn != result) {
                invalidateClaudeSample()
            }
            claudeSignIn = result
            claudeSignInFailed = result == nil
            checkingClaude = false
            await reloadClaudeSample()
            if !Task.isCancelled { claudeTask = nil }
        }
        claudeTask = task
        return task
    }

    private func invalidateClaudeSample() {
        claudeSampleCutoff = Date()
        claudeSample = nil
    }

    func googleIsStale(at date: Date) -> Bool {
        googleQuota.map { date.timeIntervalSince($0.observedAt) >= 15 * 60 } ?? false
    }
}
