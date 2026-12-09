import SwiftUI

struct ModexProviderInstallationWindow: View {
    @ObservedObject var model: ModexMenuModel
    @ObservedObject var state: ModexDashboardProviderState
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.colorScheme) private var colorScheme

    private var palette: ModexPalette { ModexTheme.palette(for: model.settings.colorTheme, colorScheme: colorScheme) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let provider = state.installProvider {
                let status = state.setup[provider] ?? .ready
                Label(ModexStrings.text(provider.titleKey), systemImage: "terminal")
                    .font(.headline)
                switch status {
                case .ready:
                    Text(ModexStrings.text("providers.setup.consent"))
                        .foregroundStyle(palette.secondaryText)
                case .installing(let phase, let budget): progress(phase, budget: budget)
                case .checkingAfterTimeout:
                    ProgressView(ModexStrings.text("providers.setup.checkingAfterTimeout"))
                case .installFailed, .verificationFailed, .timedOut:
                    let key = switch status {
                    case .verificationFailed: "providers.setup.verificationFailed"
                    case .timedOut: state.executable(for: provider) == nil ? "providers.setup.timedOut" : "providers.setup.verificationFailed"
                    default: "providers.setup.installFailed"
                    }
                    Label(ModexStrings.text(key), systemImage: "exclamationmark.triangle")
                    if state.executable(for: provider) != nil {
                        ModexProviderSetupView(provider: provider, state: state, claudePath: model.settings.claudeExecutablePath,
                                               showInstall: false, showMessage: false)
                    } else {
                        Link(ModexStrings.text("providers.setup.guide"), destination: provider.guide).font(.caption)
                    }
                default:
                    ModexProviderSetupView(provider: provider, state: state, claudePath: model.settings.claudeExecutablePath,
                                           showInstall: false)
                }
                Spacer(minLength: 4)
                Divider()
                HStack {
                    Spacer()
                    if status == .ready || canRetry(provider, status: status) {
                        Button(ModexStrings.text("providers.setup.cancel"), role: .cancel, action: close)
                        Button(ModexStrings.text(status == .ready ? "providers.setup.confirm" : "providers.setup.retry")) {
                            state.install(provider, claudePath: model.settings.claudeExecutablePath)
                        }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(provider == .claude && !model.settings.claudeExecutablePath.isEmpty)
                    } else if !status.busy {
                        Button(ModexStrings.text("providers.setup.done"), action: close)
                            .keyboardShortcut(.defaultAction)
                    }
                }
                .frame(height: 24)
            }
        }
        .padding(20)
        .frame(width: 480, height: 250)
        .background(palette.background)
        .foregroundStyle(palette.text)
        .environment(\.modexPalette, palette)
        .environment(\.modexTerminalApp, model.settings.terminalApp)
        .preferredColorScheme(model.settings.colorTheme == .black ? .dark : nil)
    }

    private func progress(_ phase: ModexProviderSetup.InstallPhase, budget: ModexProviderSetup.InstallBudget) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(ModexStrings.text(phase.labelKey), systemImage: "arrow.down.circle")
                .font(.callout.weight(.semibold))
            ProgressView().progressViewStyle(.linear)
                .accessibilityLabel(Text(ModexStrings.text(phase.labelKey)))
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = Int(budget.remaining().rounded(.up))
                let seconds = Duration.seconds(remaining).formatted(.time(pattern: .minuteSecond))
                Text(ModexStrings.format("providers.setup.timeLimit", seconds))
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(palette.secondaryText)
            Text(ModexStrings.text("providers.setup.continues"))
                .font(.caption).foregroundStyle(palette.secondaryText)
        }
    }

    private func canRetry(_ provider: ModexProviderSetup, status: ModexDashboardProviderState.SetupState) -> Bool {
        guard state.executable(for: provider) == nil else { return false }
        return status == .installFailed || status == .verificationFailed || status == .timedOut
    }

    private func close() { dismissWindow(id: ModexWindowID.providerInstallation) }
}
