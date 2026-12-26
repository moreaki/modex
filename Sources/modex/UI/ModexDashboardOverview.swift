import ModexCore
import SwiftUI

struct ModexDashboardOverview: View {
    @ObservedObject var model: ModexMenuModel
    @ObservedObject var providers: ModexDashboardProviderState
    @Binding var selection: ModexDashboardProvider
    let onSettings: (ModexDashboardProvider) -> Void

    @Environment(\.modexPalette) private var palette

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { time in
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(ModexDashboardProvider.allCases) { provider in
                        providerEntry(provider, at: time.date)
                    }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if selection != .claude || providers.claudeSample != nil {
                            ModexDashboardQuotaView(groups: groups(at: time.date), style: model.settings.dashboardStyle,
                                                    emptyKey: emptyKey(at: time.date))
                                .id(selection)
                        }
                        switch selection {
                        case .codex: codexSummary
                        case .google: googleSummary(at: time.date)
                        case .claude: claudeSummary(at: time.date)
                        }
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(selection)
            }
        }
        .onAppear { providers.refreshGoogleOnReturn() }
        .onChange(of: selection) { _, provider in
            if provider == .google { providers.refreshGoogleOnReturn() }
            if provider == .claude { providers.refreshClaudeOnReturn(configuredPath: model.settings.claudeExecutablePath) }
        }
    }

    private func providerEntry(_ provider: ModexDashboardProvider, at date: Date) -> some View {
        let selected = provider == selection
        let local = isLocal(provider)
        let connection = dataState(provider, at: date)
        return HStack(spacing: 1) {
            Button { selection = provider } label: {
                Text(provider.title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .padding(.leading, 7)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            indicator(provider, local ? .local : .missing)
            indicator(provider, connection)
        }
        .padding(.trailing, 4)
        .background(selected ? palette.surfaceHighlight : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            RoundedRectangle(cornerRadius: 6).strokeBorder(
                palette.surface.opacity(selected ? 1 : 0.45), lineWidth: 1
            )
            .allowsHitTesting(false)
        }
    }

    private enum Indicator {
        case local, missing, verified, setup, stale, unavailable, failed, checking, desktopOnly, authorized

        var key: String {
            switch self {
            case .local: "detected"
            case .missing: "missing"
            case .verified: "verified"
            case .setup: "setup"
            case .stale: "stale"
            case .unavailable: "unavailable"
            case .failed: "failed"
            case .checking: "checking"
            case .desktopOnly: "claudeDesktopOnly"
            case .authorized: "claudeAuthorized"
            }
        }

        var symbol: String {
            switch self {
            case .local: "terminal"
            case .missing: "arrow.down.doc"
            case .verified: "checkmark.seal.fill"
            case .setup, .stale: "exclamationmark.triangle.fill"
            case .unavailable: "clock.badge.questionmark"
            case .failed: "xmark.octagon.fill"
            case .checking: "clock"
            case .desktopOnly: "desktopcomputer"
            case .authorized: "person.crop.circle.badge.checkmark"
            }
        }
    }

    @ViewBuilder
    private func indicator(_ provider: ModexDashboardProvider, _ state: Indicator) -> some View {
        let desktop = state == .local && provider == .claude && providers.claudeDesktopDetected
        let key = if desktop { "dashboard.provider.claudeDesktopDetected" }
            else if provider == .claude && state == .authorized { "dashboard.provider.claudeWaiting" }
            else if provider == .claude && state != .local && state != .missing {
                providers.claudeStatus(at: Date()).labelKey
            }
            else { "dashboard.provider.\(state.key)" }
        let label = ModexStrings.format("dashboard.provider.status", provider.title,
                                        ModexStrings.text(key))
        let image = Image(systemName: desktop ? "macwindow" : state.symbol)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(indicatorColor(state))
            .frame(width: 23, height: 30)
            .contentShape(Rectangle())
        if state == .local || state == .verified || state == .checking {
            image.accessibilityLabel(Text(label)).help(label)
        } else {
            Button { onSettings(provider) } label: { image }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(label))
                .accessibilityHint(Text(ModexStrings.text("overview.configuration")))
                .help(label)
        }
    }

    private func indicatorColor(_ indicator: Indicator) -> Color {
        switch indicator {
        case .local, .verified: .green
        case .setup, .stale: ModexTheme.noticeContextColor
        case .failed: ModexTheme.criticalContextColor
        case .missing, .unavailable, .checking, .desktopOnly: palette.mutedText
        case .authorized: palette.accent
        }
    }

    private func isLocal(_ provider: ModexDashboardProvider) -> Bool {
        switch provider {
        case .codex: !model.intelligenceExecutables.isEmpty || (model.summary?.sessionsScanned ?? 0) > 0
        case .google: providers.googleExecutable != nil || providers.googleDesktopDetected
        case .claude: providers.claudeDesktopDetected || providers.claudeExecutable != nil || providers.claudeSample != nil
        }
    }

    private func dataState(_ provider: ModexDashboardProvider, at date: Date) -> Indicator {
        switch provider {
        case .codex:
            let limits = model.codexMetadata.limits
            let hasAccountData = limits.map {
                $0.planType != nil || $0.ordinaryUsageAllowed != nil || $0.rateLimitResetCredits != nil
                    || !ModexDashboardQuotaGroup.codex($0, fallback: nil, at: date).isEmpty
            } ?? false
            if model.codexMetadata.refreshFailed {
                if hasAccountData { return .stale }
                return isLocal(provider) ? .failed : .unavailable
            }
            if let observed = model.codexMetadata.limitsObservedAt, hasAccountData {
                return date.timeIntervalSince(observed) < 120 ? .verified : .stale
            }
        case .google:
            if providers.checkingGoogle && providers.googleQuota == nil { return .checking }
            if providers.googleExecutable == nil { return isLocal(provider) ? .setup : .unavailable }
            if providers.signInHandoff[.antigravity] == .active, !providers.googleQuotaVerified { return .setup }
            if providers.googleQuotaErrorKey != nil { return providers.googleQuota == nil ? .failed : .stale }
            if providers.googleIsStale(at: date) { return .stale }
            if !ModexDashboardQuotaGroup.google(providers.googleQuota, at: date).isEmpty { return .verified }
        case .claude:
            return switch providers.claudeStatus(at: date) {
            case .missing: .unavailable
            case .desktopOnly: .desktopOnly
            case .checking: .checking
            case .pending, .unavailable: .setup
            case .authorized: .authorized
            case .monitoring: .verified
            case .stale: .stale
            case .failed: .failed
            }
        }
        return isLocal(provider) ? .setup : .unavailable
    }

    private func groups(at date: Date) -> [ModexDashboardQuotaGroup] {
        switch selection {
        case .codex: ModexDashboardQuotaGroup.codex(model.codexMetadata.limits, fallback: model.summary?.latestRateLimits, at: date)
        case .google: ModexDashboardQuotaGroup.google(providers.googleQuota, at: date)
        case .claude: ModexDashboardQuotaGroup.claude(providers.claudeSample, at: date)
        }
    }

    private func emptyKey(at date: Date) -> String {
        switch selection {
        case .codex: return "dashboard.provider.noQuota"
        case .google:
            if providers.checkingGoogle { return "dashboard.provider.checking" }
            if providers.signInHandoff[.antigravity] == .active, !providers.googleQuotaVerified {
                return "dashboard.provider.googleWaitingForSignIn"
            }
            if let error = providers.googleQuotaErrorKey { return error }
            return providers.googleExecutable == nil ? "dashboard.provider.googleSetup" : "dashboard.provider.noQuota"
        case .claude: return "dashboard.provider.noQuota"
        }
    }

    private var codexSummary: some View {
        let summary = model.summary
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                metric("dashboard.threads", summary.map { $0.topLevelThreadCount.formatted() })
                metric("dashboard.provider.localTokens", summary.map { compact($0.totalTokens) })
                lifetimeTokensMetric
            }
            CodexAccountMetadataView(metadata: model.codexMetadata, isRefreshing: model.isRefreshing, compact: true,
                                     codexPath: model.settings.intelligence.codexExecutablePath)
        }
    }

    private var lifetimeTokensMetric: some View {
        let metadata = model.codexMetadata
        let total = metadata.usage?.summary?.lifetimeTokens.flatMap { $0 >= 0 ? $0 : nil }
        let exact = total?.formatted(.number.locale(ModexStrings.localizationLocale))
            ?? ModexStrings.text("overview.contextUnavailable")
        let title = ModexStrings.text("account.lifetime")
        let observed = metadata.usageObservedAt.map {
            ModexStrings.format("account.observed", ModexAccountPresentation.date($0))
        }
        let help = ["\(title): \(exact)", observed,
                    metadata.usageRefreshFailed ? ModexStrings.text("account.usageStale") : nil]
            .compactMap { $0 }.joined(separator: "\n")
        return metric("account.lifetime", ModexAccountPresentation.tokenMagnitude(total))
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(title))
            .accessibilityValue(Text(exact))
    }

    private func googleSummary(at date: Date) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !providers.checkingGoogle && !providers.googleQuotaVerified {
                Button(ModexStrings.text("dashboard.provider.googleSettings")) { onSettings(.google) }
                    .controlSize(.small)
            }
            infoRow("providers.desktop", providers.desktopCount.map { ModexStrings.format("dashboard.provider.sessions", $0) })
            infoRow("providers.gemini", providers.geminiProjectCount.map { ModexStrings.format("dashboard.provider.imports", $0) })
            ModexProviderInfoButton(provider: .google, status: providerStatus(.google, at: date), setupState: providers,
                                    claudePath: model.settings.claudeExecutablePath) {
                Text(ModexStrings.text("providers.quotaHeading")).font(.subheadline.weight(.semibold))
                Text(providers.checkingGoogle ? ModexStrings.text("dashboard.provider.checking")
                     : providers.googleQuotaErrorKey.map(ModexStrings.text) ?? providerStatus(.google, at: date))
                    .font(.callout)
                if let observed = providers.googleQuota?.observedAt {
                    infoRow(providers.googleIsStale(at: date) || providers.googleQuotaErrorKey != nil ? "providers.lastObserved" : "providers.observed",
                            ModexAccountPresentation.date(observed))
                }
                infoRow("providers.desktop", providers.desktopCount.map { ModexStrings.format("dashboard.provider.sessions", $0) })
                infoRow("providers.gemini", providers.geminiProjectCount.map { ModexStrings.format("dashboard.provider.imports", $0) })
            }
        }
    }

    private func claudeSummary(at date: Date) -> some View {
        let status = providers.claudeStatus(at: date)
        return VStack(alignment: .leading, spacing: 9) {
            if let sample = providers.claudeSample {
                infoRow("providers.model", sample.model)
                infoRow("providers.contextUsed", sample.contextUsedPercent.map {
                    ModexStrings.format("dashboard.provider.contextUsed", Int($0.rounded()))
                })
            } else {
                if let desktop = providers.claudeDesktop {
                    ModexClaudeDesktopSummary(desktop: desktop)
                    Divider()
                }
                HStack {
                    Text(ModexStrings.text(status == .authorized ? "dashboard.provider.claudeWaiting" : providers.claudeAuthorizationKey))
                        .font(.callout).foregroundStyle(palette.secondaryText)
                    Spacer()
                    Button(ModexStrings.text("dashboard.provider.claudeSettings")) { onSettings(.claude) }
                        .controlSize(.small)
                }
            }
            ModexProviderInfoButton(provider: .claude, status: ModexStrings.text(status.labelKey), setupState: providers,
                                    claudePath: model.settings.claudeExecutablePath) {
                if status == .desktopOnly {
                    Text(ModexStrings.text("dashboard.provider.claudeDesktopSetup")).font(.callout)
                } else {
                    Text(ModexStrings.text("dashboard.provider.statusLine")).font(.subheadline.weight(.semibold))
                    Text(ModexStrings.text(providers.claudeCaptureKey(at: date))).font(.callout)
                }
                if let sample = providers.claudeSample {
                    infoRow("providers.model", sample.model)
                    infoRow("providers.contextUsed", sample.contextUsedPercent.map {
                        ModexStrings.format("dashboard.provider.contextUsed", Int($0.rounded()))
                    })
                    infoRow(sample.isStale(at: date) || providers.claudeReadFailed ? "providers.lastObserved" : "providers.observed",
                            ModexAccountPresentation.date(sample.observedAt))
                }
            }
        }
    }

    private func providerStatus(_ provider: ModexDashboardProvider, at date: Date) -> String {
        ModexStrings.text("dashboard.provider.\(dataState(provider, at: date).key)")
    }

    private func metric(_ label: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value ?? ModexStrings.text("overview.contextUnavailable"))
                .font(.system(size: 15, weight: .semibold)).monospacedDigit()
            Text(ModexStrings.text(label)).font(.caption).foregroundStyle(palette.secondaryText)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func infoRow(_ label: String, _ value: String?) -> some View {
        HStack {
            Text(ModexStrings.text(label))
            Spacer()
                Text(value ?? ModexStrings.text("overview.contextUnavailable")).multilineTextAlignment(.trailing)
        }
        .font(.caption)
        .foregroundStyle(palette.secondaryText)
    }
}

struct ModexDashboardQuotaView: View {
    let groups: [ModexDashboardQuotaGroup]
    let style: ModexDashboardStyle
    var emptyKey = "dashboard.provider.noQuota"

    @Environment(\.modexPalette) private var palette
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedID: String?
    @State private var hovering = false
    @State private var hoveredRowID: String?
    @FocusState private var groupControlFocused: Bool

    private var group: ModexDashboardQuotaGroup? {
        groups.first { $0.id == selectedID } ?? groups.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let group {
                HStack(spacing: 7) {
                    Text(group.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .help(group.name)
                    quotaHoverLabel(group.rows.first { $0.id == hoveredRowID }?.label)
                    if groups.count > 1 {
                        Menu {
                            Picker(ModexStrings.text("dashboard.provider.quotaGroup"), selection: Binding(
                                get: { group.id }, set: { selectedID = $0 }
                            )) {
                                ForEach(groups) { option in Text(option.name).tag(option.id) }
                            }
                        } label: {
                            Label(ModexStrings.text("dashboard.provider.quotaGroup"), systemImage: "line.3.horizontal.decrease")
                                .font(.caption)
                        }
                        .fixedSize()
                        .controlSize(.small)
                        .focused($groupControlFocused)
                        .opacity(hovering || groupControlFocused ? 1 : 0)
                    }
                }
                .frame(height: 23)

                ForEach(group.rows) { row in
                    quotaRow(row)
                }
            } else {
                Text(ModexStrings.text(emptyKey))
                    .font(.callout)
                    .foregroundStyle(palette.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onHover { inside in
            hovering = inside
            if !inside { hoveredRowID = nil }
        }
        .onChange(of: group?.id) { _, _ in hoveredRowID = nil }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { hoveredRowID = nil }
        }
        .onDisappear { hoveredRowID = nil }
    }

    private func quotaHoverLabel(_ label: String?) -> some View {
        Color.clear.overlay(alignment: .leading) {
            Text(label ?? "")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(minWidth: 100, maxWidth: .infinity)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func quotaRow(_ row: ModexDashboardQuotaGroup.Row) -> some View {
        HStack(spacing: 8) {
            Image(systemName: windowSymbol(row.window))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hoveredRowID == row.id ? palette.text : palette.secondaryText)
                .frame(width: 22, height: 18)
                .background(hoveredRowID == row.id ? palette.surfaceHighlight : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .onHover { inside in
                    if inside { hoveredRowID = row.id }
                    else if hoveredRowID == row.id { hoveredRowID = nil }
                }
                .accessibilityLabel(Text(row.label))
            ModexDashboardQuotaBar(percent: row.percent, color: fill(row.percent))
                .frame(height: 8)
                .accessibilityHidden(true)
            Text(row.value).fontWeight(.semibold)
                .lineLimit(1).minimumScaleFactor(0.78).frame(width: 97, alignment: .trailing)
            Text(row.resetAt.map { ModexStrings.format("providers.resetAt", compactReset($0)) } ?? "")
                .foregroundStyle(palette.secondaryText)
                .lineLimit(1).minimumScaleFactor(0.80).frame(width: 100, alignment: .trailing)
        }
        .font(.caption)
        .monospacedDigit()
        .frame(height: 18)
        .accessibilityElement(children: .combine)
    }

    private func windowSymbol(_ window: ModexDashboardQuotaGroup.Window) -> String {
        switch window {
        case .fiveHour: "timer"
        case .weekly: "calendar"
        case .other: "gauge.with.dots.needle.50percent"
        }
    }

    private func fill(_ percent: Double?) -> Color {
        guard style == .colorful, let percent else { return palette.text.opacity(0.86) }
        let dark = colorScheme == .dark
        switch ModexQuotaBand(remainingPercent: percent) {
        case .red: return dark ? Color(red: 1, green: 0.41, blue: 0.49) : Color(red: 0.74, green: 0.15, blue: 0.24)
        case .yellow: return dark ? Color(red: 0.95, green: 0.79, blue: 0.22) : Color(red: 0.72, green: 0.55, blue: 0)
        case .green: return dark ? Color(red: 0.34, green: 0.81, blue: 0.47) : Color(red: 0.09, green: 0.50, blue: 0.23)
        }
    }

    private func compactReset(_ date: Date) -> String {
        Calendar.autoupdatingCurrent.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().locale(ModexStrings.localizationLocale))
    }
}

private struct ModexDashboardQuotaBar: View {
    let percent: Double?
    let color: Color
    @Environment(\.modexPalette) private var palette

    var body: some View {
        Canvas { graphics, size in
            graphics.fill(Path(CGRect(origin: .zero, size: size)), with: .color(palette.surface.opacity(0.45)))
            guard let percent else { return }
            let split = size.width * min(max(percent, 0), 100) / 100
            graphics.fill(Path(CGRect(x: 0, y: 0, width: split, height: size.height)), with: .color(color))
            var dots = Path()
            for x in stride(from: split + 2, to: size.width, by: 4) {
                for y in stride(from: 1.5, to: size.height, by: 4) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.4, height: 1.4))
                }
            }
            graphics.fill(dots, with: .color(palette.text.opacity(0.45)))
        }
        .clipShape(RoundedRectangle(cornerRadius: 2))
    }
}

#Preview("Dashboard quota windows") {
    ModexDashboardQuotaView(groups: [
        .init(id: "account", name: ModexStrings.text("account.planLimits"), rows: [
            .init(id: "short", label: ModexAccountPresentation.windowTitle(300), window: .fiveHour, percent: 22),
            .init(id: "weekly", label: ModexAccountPresentation.windowTitle(10_080), window: .weekly, percent: 89)
        ])
    ], style: .colorful)
    .padding()
    .frame(width: 510)
}
