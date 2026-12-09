import ModexCore
import SwiftUI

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
                if providers.claudeDesktopDetected {
                    Label(ModexStrings.text("dashboard.provider.claudeDesktopDetected"), systemImage: "macwindow")
                        .font(.callout)
                }
                HStack {
                    TextField(ModexStrings.text("dashboard.provider.executablePath"), text: $executablePath)
                        .onSubmit(saveExecutable)
                    Button(ModexStrings.text("dashboard.provider.applyPath"), action: saveExecutable)
                }
                if let path = providers.claudeExecutable?.path {
                    Text(path).font(.caption.monospaced()).textSelection(.enabled)
                }
                ModexProviderSetupView(provider: .claude, state: providers, claudePath: settings.claudeExecutablePath)
                Divider()
                Text(ModexStrings.text("dashboard.provider.statusLine")).font(.subheadline.weight(.semibold))
                Text(ModexStrings.text(captureKey)).font(.callout)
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
    }

    private func saveExecutable() {
        settings.claudeExecutablePath = executablePath
    }

    private var captureKey: String {
        if providers.claudeReadFailed { return "dashboard.provider.failed" }
        if providers.claudeNeedsCodeSetup { return "dashboard.provider.claudeDesktopSetup" }
        if providers.claudeSignIn?.loggedIn == false { return "dashboard.provider.claudeSignInNeeded" }
        if let sample = providers.claudeSample {
            return sample.isStale(at: Date()) ? "dashboard.provider.stale" : "dashboard.provider.verified"
        }
        return "dashboard.provider.claudeWaiting"
    }
}
