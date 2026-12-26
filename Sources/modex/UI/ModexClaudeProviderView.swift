import ModexCore
import SwiftUI

struct ModexClaudeDesktopSummary: View {
    let desktop: ModexProviderDesktopDiscovery.ClaudeDesktop
    @Environment(\.modexPalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Label(ModexStrings.text("providers.versions.claudeDesktop"), systemImage: "macwindow")
                    .font(.callout.weight(.semibold))
                if let version = desktop.version {
                    Text(ModexStrings.format("app.versionShort", version))
                        .font(.caption.monospacedDigit()).foregroundStyle(palette.secondaryText)
                        .lineLimit(1).truncationMode(.middle).help(version)
                }
                Spacer()
                if let running = desktop.running {
                    Label(ModexStrings.text(running ? "claude.desktop.running" : "claude.desktop.notRunning"),
                          systemImage: running ? "play.circle" : "stop.circle")
                        .font(.callout).foregroundStyle(palette.secondaryText)
                }
            }
            if let opened = desktop.lastOpened {
                Text(ModexStrings.format("claude.desktop.lastOpened", ModexAccountPresentation.date(opened)))
                    .font(.caption).foregroundStyle(palette.secondaryText)
            }
        }
    }
}

#Preview {
    ModexClaudeDesktopSummary(desktop: .init(version: "18.35363.2", lastOpened: .now, running: true))
        .padding().frame(width: 480)
}

struct ModexClaudeProviderView: View {
    @ObservedObject var providers: ModexDashboardProviderState
    @Binding var settings: ModexAppSettings
    @State private var executablePath = ""
    @Environment(\.modexPalette) private var palette

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Label(ModexStrings.text("dashboard.provider.claudeSettings"), systemImage: "terminal")
                    .font(.headline)
                if let desktop = providers.claudeDesktop {
                    ModexClaudeDesktopSummary(desktop: desktop)
                    if providers.claudeStatus(at: .now) == .desktopOnly {
                        Text(ModexStrings.text("dashboard.provider.claudeDesktopSetup"))
                            .font(.callout).foregroundStyle(palette.secondaryText)
                    }
                    Divider()
                }
                if providers.claudeStatus(at: .now) == .desktopOnly {
                    Text(ModexStrings.text(providers.claudeAuthorizationKey)).font(.callout)
                    DisclosureGroup(ModexStrings.text("claude.setup.optional")) {
                        codeSetup.padding(.top, 8)
                    }
                } else {
                    codeSetup
                }
                if providers.claudeSignIn?.loggedIn == true || providers.claudeSample != nil {
                    Divider()
                    capture
                }
                Link(ModexStrings.text("dashboard.provider.claudeUsage"),
                     destination: URL(string: "https://claude.ai/settings/usage")!)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(palette.background)
        .onAppear { executablePath = settings.claudeExecutablePath }
        .task(id: settings.claudeExecutablePath) {
            await providers.reload(claudePath: settings.claudeExecutablePath)
        }
        .task { await providers.monitorClaudeWhileVisible() }
    }

    private var codeSetup: some View {
        VStack(alignment: .leading, spacing: 10) {
            ModexProviderSetupView(provider: .claude, state: providers, claudePath: settings.claudeExecutablePath)
            HStack {
                TextField(ModexStrings.text("dashboard.provider.executablePath"), text: $executablePath)
                    .onSubmit(saveExecutable)
                Button(ModexStrings.text("dashboard.provider.applyPath"), action: saveExecutable)
            }
            if let path = providers.claudeExecutable?.path {
                Text(path).font(.caption.monospaced()).textSelection(.enabled)
            }
        }
    }

    @ViewBuilder private var capture: some View {
        Text(ModexStrings.text("dashboard.provider.statusLine")).font(.subheadline.weight(.semibold))
        Text(ModexStrings.text(providers.claudeCaptureKey(at: Date()))).font(.callout)
        if let sample = providers.claudeSample {
            Text(ModexStrings.format("account.observed", ModexAccountPresentation.date(sample.observedAt)))
                .font(.caption)
            if let model = sample.model {
                Text("\(ModexStrings.text("providers.model")): \(model)").font(.caption)
            }
            if let context = sample.contextUsedPercent {
                Text("\(ModexStrings.text("providers.contextUsed")): \(ModexStrings.format("dashboard.provider.contextUsed", Int(context.rounded())))")
                    .font(.caption)
            }
            ModexDashboardQuotaView(groups: ModexDashboardQuotaGroup.claude(sample, at: Date()),
                                    style: settings.dashboardStyle)
        }
        DisclosureGroup(ModexStrings.text("dashboard.provider.captureSetup")) {
            Text(ModexStrings.text("dashboard.provider.captureHelp")).font(.callout)
            if let path = Bundle.main.executableURL?.path {
                Text("'\(path.replacingOccurrences(of: "'", with: "'\\''"))' --claude-status")
                    .font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Link(ModexStrings.text("dashboard.provider.captureDocs"),
                 destination: URL(string: "https://code.claude.com/docs/en/statusline")!)
        }
    }

    private func saveExecutable() {
        settings.claudeExecutablePath = executablePath
    }
}
