import Foundation
import ModexCore

struct ModexInstalledVersion: Identifiable, Sendable {
    enum State: Equatable, Sendable { case reported(String), unavailable, notDetected }

    let id: String
    let nameKey: String
    let sourceKey: String?
    let isDesktop: Bool
    let state: State
    var executable: URL? = nil
}

enum ModexInstalledVersions {
    static func read(_ provider: ModexDashboardProvider, codexPath: String, claudePath: String) async -> [ModexInstalledVersion] {
        let worker = Task.detached(priority: .utility) {
            switch provider {
            case .codex:
                let inventory = await LocalCodexExecutableDiscoveryService(configuredPath: codexPath).discover()
                var rows = inventory.executables.map {
                    codexCLI(id: $0.path, source: $0.source, state: .reported($0.version))
                } + inventory.executablesWithoutVersions.map {
                    codexCLI(id: $0.path, source: $0.source, state: .unavailable)
                }
                if rows.isEmpty { rows.append(cli("providers.versions.codexCLI", source: nil, executable: nil)) }
                let desktops = [desktop(.codex, name: "providers.versions.codexDesktop"),
                                desktop(.chatGPT, name: "providers.versions.chatGPTDesktop")]
                let installed = desktops.filter { $0.state != .notDetected }
                return rows + (installed.isEmpty ? Array(desktops.prefix(1)) : installed)
            case .google:
                return [cli("providers.cli", source: "providers.versions.agy", executable: AntigravityQuotaService.discoverExecutable()),
                        cli("providers.versions.geminiCLI", source: "providers.versions.gemini", executable: geminiCLI()),
                        desktop(.antigravity, name: "providers.desktop")]
            case .claude:
                return [cli("providers.versions.claudeCLI", source: nil,
                            executable: ClaudeCodeMonitor.discoverExecutable(configuredPath: claudePath)),
                        desktop(.claude, name: "providers.versions.claudeDesktop")]
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private static func codexCLI(id: String, source: LocalCodexExecutableSource, state: ModexInstalledVersion.State) -> ModexInstalledVersion {
        let sourceKey = switch source {
        case .homebrew: "config.intelligenceExecutableHomebrew"
        case .codexApp: "config.intelligenceExecutableCodexApp"
        case .chatGPTApp: "config.intelligenceExecutableChatGPTApp"
        case .commandLine: "config.intelligenceExecutableCommandLine"
        case .custom: "config.intelligenceExecutableCustom"
        }
        return .init(id: id, nameKey: "providers.versions.codexCLI", sourceKey: sourceKey, isDesktop: false, state: state,
                     executable: URL(filePath: id))
    }

    private static func cli(_ name: String, source: String?, executable: URL?) -> ModexInstalledVersion {
        let state = executable.map { ModexCLIVersion.read($0).map(ModexInstalledVersion.State.reported) ?? .unavailable } ?? .notDetected
        return .init(id: name, nameKey: name, sourceKey: source, isDesktop: false, state: state, executable: executable)
    }

    private static func desktop(_ application: ModexProviderDesktopDiscovery, name: String) -> ModexInstalledVersion {
        let state = application.installation().map { $0.version.map(ModexInstalledVersion.State.reported) ?? .unavailable } ?? .notDetected
        return .init(id: name, nameKey: name, sourceKey: nil, isDesktop: true, state: state)
    }

    private static func geminiCLI() -> URL? {
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let directories = path + ["/opt/homebrew/bin", "/usr/local/bin", home.appending(path: ".local/bin").path]
        return directories.filter { $0.hasPrefix("/") }.lazy.map { URL(filePath: $0).appending(path: "gemini") }.first {
            FileManager.default.isExecutableFile(atPath: $0.path)
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
        }
    }
}
