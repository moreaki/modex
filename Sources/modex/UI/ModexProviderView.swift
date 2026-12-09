import ModexCore
import SwiftUI

struct ModexProviderView: View {
    private enum Selection: String, CaseIterable, Identifiable, Sendable {
        case cli, desktop, gemini
        var id: Self { self }
        var title: String { ModexStrings.text("providers.\(rawValue)") }
        var antigravitySource: AntigravitySource? { AntigravitySource(rawValue: rawValue) }
    }

    private enum Content: Equatable, Sendable {
        case loading, failure
        case antigravity([AntigravityObservation])
        case gemini([GeminiProjectUsage])
    }

    @Environment(\.modexPalette) private var palette
    @State private var selection: Selection = .cli
    @State private var content: Content = .loading
    @State private var refreshID = 0
    @State private var agyExecutable: URL?
    @State private var quotaTask: Task<Void, Never>?
    @State private var accountQuota: AntigravityAccountQuota?
    @State private var quotaErrorKey: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                Picker(ModexStrings.text("providers.title"), selection: $selection) {
                    ForEach(Selection.allCases) { item in Text(item.title).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: selection) { _, newSelection in
                    content = .loading
                    if newSelection == .cli { discoverQuotaExecutable() }
                    else { cancelQuotaCheck() }
                }
                Button {
                    if selection == .cli { discoverQuotaExecutable() }
                    refreshID += 1
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(ModexStrings.text("overview.refresh"))
                .accessibilityLabel(Text(ModexStrings.text("overview.refresh")))
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    Text(ModexStrings.text("providers.\(selection.rawValue)Scope"))
                        .font(.callout)
                        .foregroundStyle(palette.secondaryText)
                    if selection == .cli { accountQuotaSection }
                    contentRows
                    links
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(palette.background)
        .foregroundStyle(palette.text)
        .task(id: RefreshKey(selection: selection, revision: refreshID)) {
            await load(selection)
        }
        .onAppear { if selection == .cli { discoverQuotaExecutable() } }
        .onDisappear(perform: cancelQuotaCheck)
    }

    private struct RefreshKey: Equatable {
        let selection: Selection
        let revision: Int
    }

    private var accountQuotaSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(ModexStrings.text("providers.quotaHeading")).font(.callout.weight(.semibold))
                Spacer()
                if quotaTask != nil { ProgressView().controlSize(.small) }
                if let agyExecutable {
                    Button(ModexStrings.text("providers.checkQuota")) {
                        fetchAccountQuota(using: agyExecutable)
                    }
                    .disabled(quotaTask != nil)
                    .help(agyExecutable.path)
                } else {
                    cliSetupLink("providers.agyInstall")
                }
            }
            if agyExecutable == nil {
                message("providers.agyMissing")
            }
            if let accountQuota {
                rows(ModexProviderPresentation.accountQuotaFields(accountQuota))
                if accountQuota.buckets.isEmpty { message("providers.quotaUnavailable") }
            }
            if let quotaErrorKey, agyExecutable != nil {
                message(quotaErrorKey)
                if quotaErrorKey == "providers.agyOld" || quotaErrorKey == "providers.agyCheckFailed" {
                    cliSetupLink("providers.agySetup")
                }
            }
        }
    }

    private func cliSetupLink(_ key: String) -> some View {
        Link(ModexStrings.text(key), destination: URL(string: "https://antigravity.google/docs/getting-started/?tab=cli")!)
    }

    private func discoverQuotaExecutable() {
        let executable = AntigravityQuotaService.discoverExecutable()
        if executable != agyExecutable {
            cancelQuotaCheck()
            accountQuota = nil
        }
        agyExecutable = executable
        quotaErrorKey = nil
    }

    private func cancelQuotaCheck() {
        quotaTask?.cancel()
        quotaTask = nil
    }

    private func fetchAccountQuota(using executable: URL) {
        guard quotaTask == nil else { return }
        quotaErrorKey = nil
        quotaTask = Task {
            let service = AntigravityQuotaService(executableURL: executable)
            do {
                let snapshot = try await service.fetch()
                guard !Task.isCancelled else { return }
                quotaTask = nil
                accountQuota = snapshot
            } catch {
                guard !Task.isCancelled else { return }
                quotaTask = nil
                if error as? AntigravityQuotaService.QuotaError == .executableUnavailable {
                    discoverQuotaExecutable()
                }
                quotaErrorKey = ModexProviderPresentation.antigravityQuotaErrorKey(error)
            }
        }
    }

    @ViewBuilder
    private var contentRows: some View {
        switch content {
        case .loading:
            ProgressView().controlSize(.small)
        case .failure:
            message("providers.loadFailed")
        case .antigravity(let values):
            if values.isEmpty {
                message("providers.empty")
            } else {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(values) { item in
                            DisclosureGroup {
                                if !item.quotas.isEmpty {
                                    rows(ModexProviderPresentation.quotaFields(item))
                                    Divider()
                                }
                                rows(ModexProviderPresentation.antigravityFields(item, now: context.date))
                            } label: {
                                summary(item, now: context.date)
                            }
                            Divider()
                        }
                    }
                }
            }
        case .gemini(let projects):
            if projects.isEmpty { message("providers.empty") }
            LazyVStack(alignment: .leading, spacing: 10) {
                ForEach(projects, id: \.project) { project in
                    DisclosureGroup {
                        rows(ModexProviderPresentation.geminiFields(project))
                    } label: {
                        Text(project.project).font(.callout.weight(.medium))
                    }
                    Divider()
                }
            }
        }
    }

    private func summary(_ item: AntigravityObservation, now: Date) -> some View {
        let hasLiveSignal = item.source == .cli || item.state != nil
        let freshness = hasLiveSignal && item.isStale(at: now) ? ModexStrings.text("providers.stale") : nil
        return VStack(alignment: .leading, spacing: 3) {
            Text(ModexProviderPresentation.conversationTitle(item))
                .font(.callout.weight(.medium)).lineLimit(1)
                .help(item.id.uuidString)
            Text([item.model, item.workspace, ModexAccountPresentation.date(item.observedAt), freshness]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1)
        }
    }

    private func rows(_ fields: [ModexProviderField]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
            ForEach(fields) { field in
                GridRow {
                    Text(field.label).foregroundStyle(palette.secondaryText)
                    Text(field.value).monospacedDigit()
                }
            }
        }
        .font(.caption)
        .padding(.vertical, 9)
    }

    private func message(_ key: String) -> some View {
        Text(ModexStrings.text(key)).font(.callout).foregroundStyle(palette.secondaryText)
    }

    @ViewBuilder
    private var links: some View {
        if selection == .gemini {
            Link(ModexStrings.text("providers.aiStudio"), destination: URL(string: "https://aistudio.google.com/rate-limit")!)
        }
        Link(ModexStrings.text("providers.setup"), destination: URL(string: "https://github.com/moreaki/modex#monitor-other-providers")!)
    }

    private func load(_ selected: Selection) async {
        if let source = selected.antigravitySource {
            let monitor = ModexProviderCommand.antigravity
            let discovered = source == .desktop ? await Task.detached(priority: .utility) {
                monitor.desktopTranscriptActivity()
            }.value : nil
            guard !Task.isCancelled else { return }
            do {
                let updates = try monitor.updates(for: source)
                for await _ in updates {
                    await read(selected, desktopActivity: discovered)
                }
                return
            } catch {
                // The snapshot can remain readable when the watcher is unavailable.
            }
        }
        await read(selected)
    }

    private func read(_ selected: Selection, desktopActivity: [AntigravityObservation]? = nil) async {
        let next = await Task.detached(priority: .utility) {
            do {
                if let desktopActivity {
                    return Content.antigravity(try ModexProviderCommand.antigravity.desktopObservations(transcriptActivity: desktopActivity))
                }
                if let source = selected.antigravitySource {
                    return Content.antigravity(try ModexProviderCommand.antigravity.observations(for: source))
                }
                return Content.gemini(try ModexProviderCommand.gemini.snapshots())
            } catch {
                return Content.failure
            }
        }.value
        guard !Task.isCancelled, selection == selected else { return }
        if content != next { content = next }
    }
}

#Preview("Provider monitoring") {
    ModexProviderView().frame(width: 530, height: 460)
}
