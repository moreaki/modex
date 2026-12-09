import SwiftUI

struct ModexProviderSetupView: View {
    let provider: ModexProviderSetup
    @ObservedObject var state: ModexDashboardProviderState
    var claudePath = ""
    var showInstall = true
    var showMessage = true
    @Environment(\.openWindow) private var openWindow
    @Environment(\.modexPalette) private var palette
    @Environment(\.modexTerminalApp) private var terminalApp

    private var status: ModexDashboardProviderState.SetupState? { state.setup[provider] }
    private var installed: Bool { state.executable(for: provider) != nil }
    private var checking: Bool { provider == .antigravity ? state.checkingGoogle : state.checkingClaude }
    private var handoff: ModexDashboardProviderState.SignInHandoff? { state.signInHandoff[provider] }
    private var connected: Bool {
        switch provider {
        case .antigravity: state.googleQuotaVerified
        case .claude: state.claudeSignIn?.loggedIn == true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if status?.busy == true || checking || handoff == .opening { ProgressView().controlSize(.small) }
                if installed && status?.busy != true {
                    if !connected && handoff != .opening && handoff != .active {
                        Button { state.openSignIn(provider, preferredApp: terminalApp) } label: {
                            Label(ModexStrings.text("providers.setup.signIn"), systemImage: "arrow.up.right.square")
                        }
                        .disabled(checking)
                    }
                    Button(ModexStrings.text(provider == .antigravity ? "providers.checkQuota" : "dashboard.provider.checkSignIn")) {
                        if provider == .antigravity { state.checkGoogleQuota() }
                        else { state.checkClaudeSignIn() }
                    }
                    .disabled(checking)
                } else if showInstall, provider != .claude || claudePath.isEmpty {
                    Button {
                        state.showInstall(provider)
                        openWindow(id: ModexWindowID.providerInstallation)
                    } label: {
                        let title = status?.isInstalling == true ? ModexStrings.text("providers.setup.showProgress")
                            : ModexStrings.format("providers.setup.install", ModexStrings.text(provider.titleKey))
                        Label(title, systemImage: "arrow.down.circle")
                    }
                }
            }
            .controlSize(.small)
            .disabled(state.installProvider != provider && state.setup.values.contains(where: \.busy))
            if showMessage, let message {
                Text(message).font(.caption).foregroundStyle(palette.secondaryText)
            }
            if installed && status?.busy != true {
                Text(connectionLabel).font(.caption).foregroundStyle(palette.secondaryText)
            }
            if !installed || handoff == .failed || status == .verificationFailed {
                Link(ModexStrings.text("providers.setup.guide"), destination: provider.guide).font(.caption)
            }
        }
    }

    private var connectionLabel: String {
        if connected {
            return provider == .antigravity ? ModexStrings.text("providers.setup.quotaVerified") : claudeSignInLabel
        }
        if checking { return ModexStrings.text("providers.setup.checkingConnection") }
        switch handoff {
        case .opening: return ModexStrings.text("providers.setup.openingTerminal")
        case .active: return ModexStrings.text(provider == .antigravity ? "dashboard.provider.googleWaitingForSignIn" : "providers.setup.signInOpened")
        case .failed: return ModexStrings.text("providers.setup.terminalFailed")
        case .ended, nil:
            if provider == .claude { return claudeSignInLabel }
            return ModexStrings.text(state.googleQuotaErrorKey ?? "providers.setup.quotaNotVerified")
        }
    }

    private var claudeSignInLabel: String {
        if state.checkingClaude { return ModexStrings.text("dashboard.provider.checkingSignIn") }
        if let signIn = state.claudeSignIn {
            guard signIn.loggedIn else { return ModexStrings.text("providers.setup.signedOut") }
            if let method = signIn.method, method != .none {
                return ModexStrings.format("dashboard.provider.signedInMethod",
                    ModexStrings.text("dashboard.provider.auth.\(method.rawValue)"))
            }
            return ModexStrings.text("dashboard.provider.signedIn")
        }
        return ModexStrings.text(state.claudeSignInFailed ? "dashboard.provider.failed" : "dashboard.provider.signInUnchecked")
    }

    private var message: String? {
        switch status {
        case .installing(let phase, _): ModexStrings.text(phase.labelKey)
        case .verified(let version): ModexStrings.format("providers.setup.installed", version)
        case .installFailed: ModexStrings.text("providers.setup.installFailed")
        case .verificationFailed: ModexStrings.text("providers.setup.verificationFailed")
        case .checkingAfterTimeout: ModexStrings.text("providers.setup.checkingAfterTimeout")
        case .timedOut: ModexStrings.text(installed ? "providers.setup.verificationFailed" : "providers.setup.timedOut")
        case .ready: nil
        case nil: !installed && provider == .claude && !claudePath.isEmpty ? ModexStrings.text("providers.setup.customPath") : nil
        }
    }
}
