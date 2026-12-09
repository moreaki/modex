import SwiftUI

struct ModexInstalledVersionsView: View {
    let provider: ModexDashboardProvider
    var codexPath = ""
    var claudePath = ""
    var setupState: ModexDashboardProviderState?

    @Environment(\.modexPalette) private var palette
    @State private var rows: [ModexInstalledVersion]?

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(ModexStrings.text("providers.versions.heading")).font(.subheadline.weight(.semibold))
            if let rows {
                ForEach(rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(ModexStrings.text(row.nameKey), systemImage: row.isDesktop ? "macwindow" : "terminal")
                            if let source = row.sourceKey {
                                Text(ModexStrings.text(source)).font(.caption).foregroundStyle(palette.secondaryText)
                                    .padding(.leading, 20)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        version(row.state)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 180, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                    if let setupState, let target = setupTarget, target.titleKey == row.nameKey {
                        ModexProviderSetupView(provider: target, state: setupState, claudePath: claudePath)
                    }
                }
            } else {
                Text(ModexStrings.text("providers.versions.checking")).foregroundStyle(palette.secondaryText)
            }
        }
        .font(.callout)
        .task(id: [codexPath, claudePath, setupTarget.flatMap { setupState?.executable(for: $0)?.path } ?? ""]) {
            let inventory = await ModexInstalledVersions.read(provider, codexPath: codexPath, claudePath: claudePath)
            guard !Task.isCancelled else { return }
            rows = inventory
        }
    }

    private var setupTarget: ModexProviderSetup? {
        switch provider {
        case .codex: nil
        case .google: .antigravity
        case .claude: .claude
        }
    }

    @ViewBuilder private func version(_ state: ModexInstalledVersion.State) -> some View {
        switch state {
        case .reported(let version): Text(version).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
        case .unavailable: Text(ModexStrings.text("providers.versions.unavailable")).foregroundStyle(palette.secondaryText)
        case .notDetected: Text(ModexStrings.text("providers.versions.notDetected")).foregroundStyle(palette.secondaryText)
        }
    }
}

struct ModexProviderInfoButton<Content: View>: View {
    let provider: ModexDashboardProvider
    let status: String
    @ObservedObject var setupState: ModexDashboardProviderState
    var claudePath = ""
    @ViewBuilder let content: () -> Content

    @Environment(\.modexPalette) private var palette
    @State private var presented = false

    var body: some View {
        Button { presented.toggle() } label: {
            HStack {
                Label(provider.title, systemImage: "person.crop.circle")
                Text(status)
                Spacer()
                Image(systemName: "info.circle")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(palette.secondaryText)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text(ModexStrings.text("providers.versions.heading")))
        .popover(isPresented: $presented) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(ModexStrings.format("providers.versions.info", provider.title)).font(.headline)
                    ModexInstalledVersionsView(provider: provider, claudePath: claudePath, setupState: setupState)
                    Divider()
                    content()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
            .frame(width: 420)
            .frame(maxHeight: 520)
            .background(palette.background)
            .foregroundStyle(palette.text)
        }
    }
}
