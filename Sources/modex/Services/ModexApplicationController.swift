import Darwin
import Foundation
import ModexCore

@MainActor
final class ModexApplicationController: ObservableObject {
    let model: ModexMenuModel

    private let settingsStore: ModexSettingsStore
    private let intelligenceConnectionStore: ModexIntelligenceConnectionStore
    private let monitor: ModexMonitor
    private let metadataService = LocalCodexMetadataService()
    private var metadataTask: Task<Void, Never>?
    private var metadataRefreshTask: Task<Void, Never>?
    private let historyStore: ModexHistoryStore?
    private let signalEngine = ModexSignalEngine()
    private let agentEvidenceBuilder = ModexAgentInsightEvidenceBuilder()
    private var settings: ModexAppSettings
    private var latestSummary: ModexSummary?
    private var latestSummaryConfiguration: ModexMonitorConfiguration?
    private var historyScopeRevision = UUID()
    private var refreshTask: Task<Void, Never>?
    private var refreshRequestedAfterCurrent = false
    private var refreshLoopTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    private var intelligenceTestTask: Task<Void, Never>?
    private var intelligenceExecutableTask: Task<Void, Never>?
    private var intelligenceCapabilityTask: Task<Void, Never>?
    private var agentInsightTasks: [String: Task<Void, Never>] = [:]
    private var hasStarted = false

    init() {
        ModexStartupMigrationCatalog.run()
        let settingsStore = ModexSettingsStore()
        let settings = settingsStore.load()
        let intelligenceConnectionStore = ModexIntelligenceConnectionStore()
        let historyStore = try? ModexHistoryStore(databaseURL: ModexHistoryStore.defaultDatabaseURL())
        self.settingsStore = settingsStore
        self.intelligenceConnectionStore = intelligenceConnectionStore
        self.settings = settings
        monitor = ModexMonitor(configuration: settings.monitorConfiguration, accountClient: .shared)
        self.historyStore = historyStore
        model = ModexMenuModel(
            settings: settings,
            intelligenceConnectionState: intelligenceConnectionStore.state(for: settings.intelligence)
        )
        if let results = try? historyStore?.agentInsightResults() {
            var latestResults: [String: ModexAgentInsightResult] = [:]
            for result in results {
                guard latestResults[result.sourceInsightID]?.generatedAt ?? .distantPast
                    <= result.generatedAt
                else {
                    continue
                }
                latestResults[result.sourceInsightID] = result
            }
            model.agentInsightResults = latestResults
        }
    }

    deinit {
        metadataTask?.cancel()
        metadataRefreshTask?.cancel()
        refreshTask?.cancel()
        refreshLoopTask?.cancel()
        historyTask?.cancel()
        intelligenceTestTask?.cancel()
        intelligenceExecutableTask?.cancel()
        intelligenceCapabilityTask?.cancel()
        for task in agentInsightTasks.values {
            task.cancel()
        }
    }

    func start() {
        guard hasStarted == false else {
            return
        }
        hasStarted = true
        metadataTask = Task { [weak self, metadataService] in
            let updates = await metadataService.updates()
            for await metadata in updates {
                guard let self else { return }
                let previous = model.codexMetadata
                if previous.limits != nil && (metadata.limits == nil
                    || (previous.limits?.accountId != nil && metadata.limits?.accountId != nil
                        && previous.limits?.accountId != metadata.limits?.accountId)) {
                    // Catalog availability is account-specific too. Rediscover in
                    // the background; never carry an old account's picker forward.
                    model.intelligenceCapabilities = nil
                    discoverIntelligenceCapabilities()
                }
                model.codexMetadata = metadata
                if settings.currentCodexAccountOnly && previous.accountHistoryEpoch != metadata.accountHistoryEpoch {
                    invalidateLocalHistory()
                    requestRefreshAfterCurrent()
                } else if let latestSummary {
                    model.summary = latestSummary.enriched(with: metadata)
                }
            }
        }
        discoverIntelligenceExecutables()
        refresh()
        scheduleRefreshLoop()
    }

    func refresh() {
        refreshMetadata()
        guard refreshTask == nil else {
            return
        }

        let configuration = settings.monitorConfiguration
        let scopeRevision = historyScopeRevision
        model.isRefreshing = true
        refreshTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await monitor.update(configuration: configuration)
            let result = await monitor.refresh { [weak self] summary in
                await self?.receiveRefreshProgress(summary, configuration: configuration, scopeRevision: scopeRevision)
            }
            finishRefresh(result, configuration: configuration, scopeRevision: scopeRevision)
        }
    }

    private func refreshMetadata() {
        guard metadataRefreshTask == nil else { return }
        let path = settings.intelligence.codexExecutablePath
        let archived = settings.includeArchivedSessions
        metadataRefreshTask = Task { [weak self, metadataService] in
            await metadataService.refresh(executablePath: path, includeArchived: archived)
            guard let self else { return }
            metadataRefreshTask = nil
            if path != settings.intelligence.codexExecutablePath { refreshMetadata() }
        }
    }

    func apply(settings newSettings: ModexAppSettings) {
        let oldSettings = settings
        settings = newSettings.normalized()
        settingsStore.save(settings)
        model.settings = settings
        if oldSettings.currentCodexAccountOnly != settings.currentCodexAccountOnly
            || (settings.currentCodexAccountOnly && (
                oldSettings.includeArchivedSessions != settings.includeArchivedSessions
                    || oldSettings.intelligence.codexExecutablePath != settings.intelligence.codexExecutablePath
            )) {
            invalidateLocalHistory()
        }
        if oldSettings.intelligence.model != settings.intelligence.model {
            intelligenceConnectionStore.invalidate(for: oldSettings.intelligence)
        }
        if oldSettings.intelligence != settings.intelligence {
            intelligenceTestTask?.cancel()
            intelligenceTestTask = nil
            for task in agentInsightTasks.values {
                task.cancel()
            }
            agentInsightTasks.removeAll()
            model.runningAgentInsightIDs.removeAll()
            model.intelligenceConnectionState = intelligenceConnectionStore.state(
                for: settings.intelligence
            )
        }

        if oldSettings.intelligence.codexExecutablePath != settings.intelligence.codexExecutablePath {
            model.intelligenceCapabilities = nil
            model.codexMetadata = CodexMetadataSnapshot()
            metadataRefreshTask?.cancel()
            refreshMetadata()
            if model.intelligenceExecutables.contains(where: {
                $0.path == settings.intelligence.codexExecutablePath
            }) {
                discoverIntelligenceCapabilities(after: .milliseconds(150))
            } else {
                discoverIntelligenceExecutables(after: .milliseconds(350))
            }
        } else {
            applyUnavailableIntelligenceModelIfNeeded()
        }

        if oldSettings.refreshIntervalSeconds != settings.refreshIntervalSeconds {
            scheduleRefreshLoop()
        }

        if oldSettings.monitorConfiguration != settings.monitorConfiguration {
            requestRefreshAfterCurrent()
        }
    }

    func openCodexFolder() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [settings.monitorConfiguration.codexHome.path]
        try? process.run()
    }

    func flushScanCache() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            await monitor.flushCache()
            requestRefreshAfterCurrent()
        }
    }

    func testIntelligenceConnection() {
        guard settings.intelligence.enabled,
              settings.intelligence.provider != .off
        else {
            model.intelligenceConnectionState = .off
            return
        }
        guard !applyUnavailableIntelligenceModelIfNeeded() else { return }

        model.intelligenceConnectionState = .testing
        let intelligence = settings.intelligence
        intelligenceTestTask?.cancel()
        intelligenceTestTask = Task(priority: .utility) { [weak self] in
            let result = await Self.runIntelligenceConnectionTest(settings: intelligence)
            guard Task.isCancelled == false else {
                return
            }
            guard let self, self.settings.intelligence == intelligence else {
                return
            }
            intelligenceTestTask = nil
            updateIntelligenceConnection(result, for: intelligence)
        }
    }

    func refreshIntelligenceModels() {
        discoverIntelligenceCapabilities()
    }

    private func discoverIntelligenceExecutables(after delay: Duration = .zero) {
        intelligenceExecutableTask?.cancel()
        let configuredPath = settings.intelligence.codexExecutablePath
        model.isDiscoveringIntelligenceExecutables = true

        intelligenceExecutableTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else {
                return
            }
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }

            let discovery = await LocalCodexExecutableDiscoveryService(
                configuredPath: configuredPath
            ).discover()
            guard Task.isCancelled == false,
                  settings.intelligence.codexExecutablePath == configuredPath
            else {
                return
            }

            model.intelligenceExecutables = discovery.executables
            model.isDiscoveringIntelligenceExecutables = false
            intelligenceExecutableTask = nil

            if configuredPath.contains("/") == false,
               let resolvedPath = discovery.resolvedConfiguredPath,
               resolvedPath != configuredPath
            {
                let previousConnectionState = model.intelligenceConnectionState
                var updatedSettings = settings
                updatedSettings.intelligence.codexExecutablePath = resolvedPath
                apply(settings: updatedSettings)
                if case .connected(let verifiedAt) = previousConnectionState {
                    intelligenceConnectionStore.recordConnected(
                        at: verifiedAt,
                        for: settings.intelligence
                    )
                    model.intelligenceConnectionState = .connected(verifiedAt)
                }
            } else {
                discoverIntelligenceCapabilities()
            }
        }
    }

    private func discoverIntelligenceCapabilities(after delay: Duration = .zero) {
        intelligenceCapabilityTask?.cancel()
        let executablePath = settings.intelligence.codexExecutablePath
        model.isDiscoveringIntelligenceCapabilities = true
        model.intelligenceCapabilityError = nil

        intelligenceCapabilityTask = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else {
                return
            }
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }

            do {
                let capabilities = try await LocalCodexCapabilityDiscoveryService(
                    executablePath: executablePath
                ).discover()
                guard Task.isCancelled == false,
                      settings.intelligence.codexExecutablePath == executablePath
                else {
                    return
                }

                model.intelligenceCapabilities = capabilities
                model.isDiscoveringIntelligenceCapabilities = false
                model.intelligenceCapabilityError = nil
                intelligenceCapabilityTask = nil

                let normalized = settings.intelligence.normalized(using: capabilities)
                if normalized != settings.intelligence {
                    var updatedSettings = settings
                    updatedSettings.intelligence = normalized
                    apply(settings: updatedSettings)
                }
                if !applyUnavailableIntelligenceModelIfNeeded(),
                   case .limited = model.intelligenceConnectionState {
                    model.intelligenceConnectionState = intelligenceConnectionStore.state(for: settings.intelligence)
                }
            } catch {
                guard Task.isCancelled == false,
                      settings.intelligence.codexExecutablePath == executablePath
                else {
                    return
                }
                let message = Self.intelligenceCapabilityErrorMessage(error)
                model.isDiscoveringIntelligenceCapabilities = false
                model.intelligenceCapabilityError = message
                intelligenceCapabilityTask = nil
                if settings.intelligence.enabled, settings.intelligence.provider != .off {
                    model.intelligenceConnectionState = .limited(message)
                }
            }
        }
    }

    func requestAgentInsight(_ insight: ModexInsight) {
        guard settings.intelligence.enabled,
              settings.intelligence.provider != .off,
              let summary = latestSummary
        else {
            model.intelligenceConnectionState = intelligenceConnectionStore.state(
                for: settings.intelligence
            )
            return
        }

        let baseInsight = model.insights.first { $0.id == insight.id } ?? insight
        startAgentInsight(baseInsight, summary: summary, retryIfChanged: true)
    }

    private func startAgentInsight(
        _ baseInsight: ModexInsight,
        summary: ModexSummary,
        retryIfChanged: Bool
    ) {
        guard !applyUnavailableIntelligenceModelIfNeeded() else { return }
        let request = agentEvidenceBuilder.request(
            for: baseInsight,
            summary: summary,
            history: model.history,
            includeCommandNames: true
        )

        agentInsightTasks[baseInsight.id]?.cancel()
        model.agentInsightErrors[baseInsight.id] = nil
        model.runningAgentInsightIDs.insert(baseInsight.id)

        let settings = settings.intelligence
        let historyStore = historyStore
        agentInsightTasks[baseInsight.id] = Task.detached(priority: .utility) { [weak self] in
            do {
                let result = try await Self.runAgentInsight(request: request, settings: settings)
                guard Task.isCancelled == false else {
                    return
                }
                try? historyStore?.save(agentInsight: result)
                await MainActor.run {
                    guard let self, !Task.isCancelled else {
                        return
                    }
                    self.agentInsightTasks[baseInsight.id] = nil
                    self.model.agentInsightErrors[baseInsight.id] = nil
                    self.model.agentInsightResults[baseInsight.id] = result
                    if self.settings.intelligence == settings {
                        self.intelligenceConnectionStore.recordConnected(
                            at: result.generatedAt,
                            for: settings
                        )
                        self.model.intelligenceConnectionState = .connected(result.generatedAt)
                    }

                    if retryIfChanged,
                       let currentInsight = self.model.insights.first(where: { $0.id == baseInsight.id }),
                       currentInsight.agentFingerprint != result.sourceFingerprint,
                       let latestSummary = self.latestSummary
                    {
                        self.startAgentInsight(
                            currentInsight,
                            summary: latestSummary,
                            retryIfChanged: false
                        )
                        return
                    }

                    self.model.runningAgentInsightIDs.remove(baseInsight.id)
                }
            } catch {
                guard Task.isCancelled == false else {
                    return
                }
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self?.agentInsightTasks[baseInsight.id] = nil
                    self?.model.runningAgentInsightIDs.remove(baseInsight.id)
                    let message = Self.intelligenceErrorMessage(error)
                    self?.model.agentInsightErrors[baseInsight.id] = message
                    if let self, self.settings.intelligence == settings {
                        self.intelligenceConnectionStore.invalidate(for: settings)
                        self.model.intelligenceConnectionState = .failed(message)
                    }
                }
            }
        }
    }

    /// A catalog transport failure cannot establish that a model was removed.
    /// A completed catalog can, and takes precedence over cached verification.
    @discardableResult
    private func applyUnavailableIntelligenceModelIfNeeded() -> Bool {
        let intelligence = settings.intelligence
        guard intelligence.enabled, intelligence.provider != .off,
              intelligence.isModelUnavailable(in: model.intelligenceCapabilities)
        else { return false }
        intelligenceTestTask?.cancel()
        intelligenceTestTask = nil
        for task in agentInsightTasks.values { task.cancel() }
        agentInsightTasks.removeAll()
        model.runningAgentInsightIDs.removeAll()
        intelligenceConnectionStore.invalidate(for: intelligence)
        model.intelligenceConnectionState = .limited(ModexStrings.text("config.intelligenceReplaceModelHelp"))
        return true
    }

    func flushAgentInsightCache() {
        try? historyStore?.deleteAgentInsightResults()
        model.agentInsightResults.removeAll()
        model.agentInsightErrors.removeAll()
    }

    func quit() {
        refreshTask?.cancel()
        refreshLoopTask?.cancel()
        Task {
            await LocalCodexAppServerClient.shared.shutdown()
            Darwin.exit(0)
        }
    }

    private func scheduleRefreshLoop() {
        refreshLoopTask?.cancel()

        let interval = settings.refreshIntervalSeconds
        refreshLoopTask = Task { @MainActor [weak self] in
            while Task.isCancelled == false {
                do {
                    try await Task.sleep(nanoseconds: Self.nanoseconds(for: interval))
                } catch {
                    return
                }

                guard Task.isCancelled == false else {
                    return
                }
                self?.refresh()
            }
        }
    }

    private func finishRefresh(
        _ result: ModexRefreshResult,
        configuration: ModexMonitorConfiguration,
        scopeRevision: UUID
    ) {
        refreshTask = nil

        if configuration == settings.monitorConfiguration, scopeRevision == historyScopeRevision {
            switch result {
            case .success(let summary) where summary.localHistoryScope == .unavailable:
                invalidateLocalHistory()
            case .success(let summary):
                let expected: CodexLocalHistoryScope = configuration.currentCodexAccountOnly ? .currentAccount : .allLocal
                if summary.localHistoryScope != expected {
                    invalidateLocalHistory()
                    model.isRefreshing = false
                    requestRefreshAfterCurrent()
                    return
                }
                latestSummary = summary
                latestSummaryConfiguration = configuration
                model.readFailureMessage = nil
                model.summary = summary.enriched(with: model.codexMetadata)
                model.insights = signalEngine.insights(
                    for: summary,
                    history: model.history,
                    thresholds: settings.signalThresholds
                )
                if summary.localHistoryScope == .allLocal { updateHistory(for: summary) }
            case .failure(let message):
                if configuration.currentCodexAccountOnly { invalidateLocalHistory() }
                model.readFailureMessage = message
                if latestSummary == nil {
                    model.summary = nil
                }
            }
        }

        if refreshRequestedAfterCurrent {
            refreshRequestedAfterCurrent = false
            refresh()
        } else {
            model.isRefreshing = false
        }
    }

    private func receiveRefreshProgress(
        _ summary: ModexSummary,
        configuration: ModexMonitorConfiguration,
        scopeRevision: UUID
    ) {
        let expected: CodexLocalHistoryScope = configuration.currentCodexAccountOnly ? .currentAccount : .allLocal
        guard configuration == settings.monitorConfiguration, scopeRevision == historyScopeRevision,
              summary.localHistoryScope == expected else {
            return
        }
        model.readFailureMessage = nil
        model.summary = mergedProgressSummary(summary, configuration: configuration).enriched(with: model.codexMetadata)
    }

    private func mergedProgressSummary(
        _ progress: ModexSummary,
        configuration: ModexMonitorConfiguration
    ) -> ModexSummary {
        guard configuration.currentCodexAccountOnly == false,
              latestSummaryConfiguration == configuration,
              let latestSummary,
              let metrics = progress.scanMetrics,
              metrics.filesParsed < metrics.filesSelected
        else {
            return progress
        }

        var sessionsByPath = Dictionary(
            uniqueKeysWithValues: latestSummary.sessions.map { ($0.fileURL.path, $0) }
        )
        for session in progress.sessions {
            sessionsByPath[session.fileURL.path] = session
        }
        return ModexSummary(
            sessions: Array(sessionsByPath.values),
            scanMetrics: metrics,
            accountRateLimits: latestSummary.latestRateLimits,
            accountRateLimitsObservedAt: latestSummary.latestRateLimitsObservedAt
        )
    }

    private func requestRefreshAfterCurrent() {
        if refreshTask == nil {
            refresh()
        } else {
            refreshRequestedAfterCurrent = true
        }
    }

    private func invalidateLocalHistory() {
        historyScopeRevision = UUID()
        latestSummary = nil
        latestSummaryConfiguration = nil
        model.summary = nil
        model.history = nil
        model.insights = []
        model.readFailureMessage = nil
        historyTask?.cancel()
        historyTask = nil
    }

    private func updateIntelligenceConnection(
        _ state: ModexIntelligenceConnectionState,
        for settings: ModexIntelligenceSettings
    ) {
        switch state {
        case .connected(let date):
            intelligenceConnectionStore.recordConnected(at: date, for: settings)
        case .limited, .failed:
            intelligenceConnectionStore.invalidate(for: settings)
        case .off, .unknown, .testing:
            break
        }
        model.intelligenceConnectionState = state
    }

    private static func nanoseconds(for interval: TimeInterval) -> UInt64 {
        UInt64(max(1, interval) * 1_000_000_000)
    }

    nonisolated private static func runIntelligenceConnectionTest(
        settings: ModexIntelligenceSettings
    ) async -> ModexIntelligenceConnectionState {
        switch settings.provider {
        case .off:
            return .off
        case .localCodex:
            do {
                let service = LocalCodexAgentInsightService(
                    configuration: settings.localCodexConfiguration
                )
                let result = try await service.testConnection()
                return .connected(result.generatedAt)
            } catch {
                return .failed(intelligenceErrorMessage(error))
            }
        }
    }

    nonisolated private static func runAgentInsight(
        request: ModexAgentInsightRequest,
        settings: ModexIntelligenceSettings
    ) async throws -> ModexAgentInsightResult {
        switch settings.provider {
        case .off:
            throw ModexAgentInsightServiceError.codexUnavailable("off")
        case .localCodex:
            let service = LocalCodexAgentInsightService(
                configuration: settings.localCodexConfiguration
            )
            return try await service.analyze(request: request)
        }
    }

    nonisolated private static func intelligenceErrorMessage(_ error: Error) -> String {
        guard let error = error as? ModexAgentInsightServiceError else {
            return String(describing: error)
        }

        switch error {
        case .codexUnavailable(let path):
            return ModexStrings.format("config.intelligenceErrorUnavailable", path)
        case .timedOut(let seconds):
            return ModexStrings.format("config.intelligenceErrorTimedOut", seconds)
        case .processFailed(let status, let detail):
            if detail.isEmpty {
                return ModexStrings.format("config.intelligenceErrorProcess", status)
            }
            return ModexStrings.format("config.intelligenceErrorProcessDetail", status, detail)
        case .missingOutput:
            return ModexStrings.text("config.intelligenceErrorMissingOutput")
        case .invalidOutput(let detail):
            return ModexStrings.format("config.intelligenceErrorInvalidOutput", detail)
        }
    }

    nonisolated private static func intelligenceCapabilityErrorMessage(_ error: Error) -> String {
        guard let error = error as? LocalCodexCapabilityDiscoveryError else {
            return String(describing: error)
        }

        switch error {
        case .codexUnavailable(let path):
            return ModexStrings.format("config.intelligenceErrorUnavailable", path)
        case .timedOut(let seconds):
            return ModexStrings.format("config.intelligenceErrorTimedOut", seconds)
        case .processFailed(let status, let detail):
            if detail.isEmpty {
                return ModexStrings.format("config.intelligenceErrorProcess", status)
            }
            return ModexStrings.format("config.intelligenceErrorProcessDetail", status, detail)
        case .malformedResponse:
            return ModexStrings.text("config.intelligenceCapabilitiesMalformed")
        case .noModels:
            return ModexStrings.text("config.intelligenceCapabilitiesEmpty")
        }
    }

    private func updateHistory(for summary: ModexSummary) {
        historyTask?.cancel()
        guard let historyStore else {
            return
        }

        let thresholds = settings.signalThresholds
        let scopeRevision = historyScopeRevision
        historyTask = Task.detached(priority: .utility) { [historyStore] in
            do {
                try historyStore.record(summary: summary)
                let history = try historyStore.snapshot()
                let insights = ModexSignalEngine().insights(
                    for: summary,
                    history: history,
                    thresholds: thresholds
                )
                guard Task.isCancelled == false else {
                    return
                }
                await MainActor.run {
                    guard self.historyScopeRevision == scopeRevision, !self.settings.currentCodexAccountOnly else { return }
                    self.model.history = history
                    self.model.insights = insights
                }
            } catch {
                guard Task.isCancelled == false else {
                    return
                }
                await MainActor.run {
                    guard self.historyScopeRevision == scopeRevision, !self.settings.currentCodexAccountOnly else { return }
                    self.model.insights = self.signalEngine.insights(
                        for: summary,
                        history: self.model.history,
                        thresholds: thresholds
                    )
                }
            }
        }
    }
}

private extension ModexAppSettings {
    var signalThresholds: ModexSignalThresholds {
        ModexSignalThresholds(
            yellowPercent: contextThresholds.yellowPercent,
            orangePercent: contextThresholds.orangePercent,
            redPercent: contextThresholds.redPercent
        )
    }
}
