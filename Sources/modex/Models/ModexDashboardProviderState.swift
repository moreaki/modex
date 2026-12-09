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

    enum GoogleCheckTrigger { case automatic, reload, signIn }

    struct GoogleConnection: Sendable {
        let discover: @Sendable () async -> URL?
        let fetch: @Sendable (URL) async throws -> AntigravityAccountQuota

        static let local = Self(discover: {
            await Task.detached(priority: .utility) { AntigravityQuotaService.discoverExecutable() }.value
        }, fetch: { try await AntigravityQuotaService(executableURL: $0).fetch() })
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
    @Published private(set) var claudeDesktopDetected = false
    @Published private(set) var claudeExecutable: URL?
    @Published private(set) var claudeSample: ClaudeCodeMonitor.Observation?
    @Published private(set) var claudeSignIn: ClaudeCodeMonitor.SignIn?
    @Published private(set) var claudeSignInFailed = false
    @Published private(set) var claudeReadFailed = false
    @Published private(set) var checkingClaude = false

    private var googleTask: Task<Void, Never>?
    private var lastGoogleCheck: TimeInterval?
    private var claudeTask: Task<Void, Never>?
    private var setupTasks: [ModexProviderSetup: Task<Void, Never>] = [:]
    private var signInTasks: [ModexProviderSetup: Task<Void, Never>] = [:]
    private var claudeSampleCutoff = Date.distantPast
    private var refreshGeneration = 0
    private var claudeDesktopRefreshGeneration = 0
    private var claudeReadGeneration = 0
    private let runInstall: InstallRunner
    private let recoverVersion: @Sendable (ModexProviderSetup, String) async -> String?
    private let googleConnection: GoogleConnection

    init(runInstall: @escaping InstallRunner = { provider, budget, onPhase in
        try await provider.install(budget: budget, onPhase: onPhase)
    }, recoverVersion: @escaping @Sendable (ModexProviderSetup, String) async -> String? = { provider, path in
        await provider.installedVersionAfterTimeout(claudePath: path)
    }, googleConnection: GoogleConnection = .local) {
        self.runInstall = runInstall
        self.recoverVersion = recoverVersion
        self.googleConnection = googleConnection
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
            await reload(claudePath: claudePath, forceGoogleCheck: provider == .antigravity)
            if case .verified = state {
                if provider == .claude { checkClaudeSignIn() }
            }
        }
    }

    func openSignIn(_ provider: ModexProviderSetup, preferredApp: ModexTerminalApp) {
        guard setupTasks[provider] == nil, signInTasks[provider] == nil, let executable = executable(for: provider) else { return }
        signInHandoff[provider] = .opening
        signInTasks[provider] = Task { [weak self] in
            do {
                let session = try await provider.openSignIn(executable: executable, preferredApp: preferredApp)
                self?.signInHandoff[provider] = .active
                let retryUntil = ProcessInfo.processInfo.systemUptime + 180
                while session.isActive {
                    if provider == .antigravity, ProcessInfo.processInfo.systemUptime < retryUntil {
                        self?.refreshGoogleConnection(.signIn)
                    }
                    try await Task.sleep(for: .seconds(1))
                }
                guard let self, !Task.isCancelled else { return }
                signInHandoff[provider] = .ended
                signInTasks[provider] = nil
                if provider == .antigravity {
                    await googleTask?.value
                    if !googleQuotaVerified { refreshGoogleConnection(.reload) }
                } else { checkClaudeSignIn() }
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

    func reload(claudePath: String, forceGoogleCheck: Bool = false) async {
        if forceGoogleCheck { refreshGoogleConnection(.reload) }
        else { refreshGoogleOnReturn() }
        refreshGeneration += 1
        let generation = refreshGeneration
        await reloadClaudeDesktop()
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        let readings = await Task.detached(priority: .utility) {
            let claude = ClaudeCodeMonitor.discoverExecutable(configuredPath: claudePath)
            let desktop = (try? ModexProviderCommand.antigravity.observations(for: .desktop))?.count
            let gemini = (try? ModexProviderCommand.gemini.snapshots())?.count
            let installed = ["/Applications/Antigravity.app",
                             FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications/Antigravity.app").path]
                .contains(where: FileManager.default.fileExists(atPath:))
            let cliActivity = (try? ModexProviderCommand.antigravity.observations(for: .cli))?.isEmpty == false
            return (claude, desktop, gemini, installed || cliActivity)
        }.value
        guard !Task.isCancelled, generation == refreshGeneration else { return }
        desktopCount = readings.1
        geminiProjectCount = readings.2
        googleDesktopDetected = readings.3 || (readings.1 ?? 0) > 0
        if let previous = claudeExecutable, previous != readings.0 {
            claudeTask?.cancel()
            claudeSignIn = nil
            claudeSignInFailed = false
            checkingClaude = false
            claudeSampleCutoff = Date()
            claudeSample = nil
        }
        claudeExecutable = readings.0
        await reloadClaudeSample()
    }

    func reloadClaudeDesktop() async {
        claudeDesktopRefreshGeneration += 1
        let generation = claudeDesktopRefreshGeneration
        let detected = await Task.detached(priority: .utility) {
            ModexProviderDesktopDiscovery.claude.installation() != nil
        }.value
        guard !Task.isCancelled, generation == claudeDesktopRefreshGeneration else { return }
        if claudeDesktopDetected != detected { claudeDesktopDetected = detected }
    }

    var claudeNeedsCodeSetup: Bool {
        claudeDesktopDetected && claudeExecutable == nil && claudeSample == nil
    }

    func reloadClaudeSample() async {
        claudeReadGeneration += 1
        let generation = claudeReadGeneration
        let result = await Task.detached(priority: .utility) {
            Result { try ModexProviderCommand.claude.latest() }
        }.value
        guard !Task.isCancelled, generation == claudeReadGeneration else { return }
        switch result {
        case .success(let sample):
            claudeReadFailed = false
            claudeSample = sample.flatMap { $0.observedAt > claudeSampleCutoff ? $0 : nil }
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
    func refreshGoogleConnection(_ trigger: GoogleCheckTrigger = .automatic,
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
        guard let claudeExecutable, !checkingClaude else { return }
        checkingClaude = true
        claudeTask = Task { [weak self] in
            let result: ClaudeCodeMonitor.SignIn?
            do { result = try await ClaudeCodeMonitor.checkSignIn(executable: claudeExecutable) }
            catch { result = nil }
            guard let self, !Task.isCancelled else { return }
            if result?.loggedIn == false || (claudeSignIn != nil && result != nil && claudeSignIn != result) {
                claudeSampleCutoff = Date()
                claudeSample = nil
            }
            claudeSignIn = result
            claudeSignInFailed = result == nil || result?.loggedIn == false
            checkingClaude = false
        }
    }

    func googleIsStale(at date: Date) -> Bool {
        googleQuota.map { date.timeIntervalSince($0.observedAt) >= 15 * 60 } ?? false
    }
}
