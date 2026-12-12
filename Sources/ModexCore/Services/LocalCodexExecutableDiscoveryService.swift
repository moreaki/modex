import Foundation

public struct LocalCodexExecutableDiscoveryService: Sendable {
    public let configuredPath: String

    public init(configuredPath: String = "codex") {
        let configuredPath = configuredPath.trimmingCharacters(in: .whitespacesAndNewlines)
        self.configuredPath = configuredPath.isEmpty ? "codex" : configuredPath
    }

    public func discover() async -> LocalCodexExecutableDiscovery {
        let worker = Task.detached(priority: .utility) {
            discoverBlocking()
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }

    private func discoverBlocking() -> LocalCodexExecutableDiscovery {
        let configuredCandidates = resolvedPaths(for: configuredPath)
        var candidates = configuredCandidates
        candidates.append(contentsOf: Self.knownApplicationPaths)
        candidates.append(contentsOf: resolvedPaths(for: "codex"))
        candidates.append("/opt/homebrew/bin/codex")
        candidates.append("/usr/local/bin/codex")

        var seen: Set<String> = []
        let uniqueCandidates = candidates.compactMap { candidate -> String? in
            let path = NSString(string: candidate).expandingTildeInPath
            let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
            guard seen.insert(normalized).inserted,
                  FileManager.default.isExecutableFile(atPath: normalized),
                  (try? URL(filePath: normalized).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
            else {
                return nil
            }
            return normalized
        }

        var executables: [LocalCodexExecutable] = []
        var unversioned: [LocalCodexExecutableDiscovery.UnversionedExecutable] = []
        for path in uniqueCandidates {
            if Task.isCancelled { break }
            let source = Self.source(for: path, configuredPath: configuredPath)
            if let version = ModexCLIVersion.read(URL(filePath: path)) {
                executables.append(.init(path: path, version: version, source: source))
            } else {
                unversioned.append(.init(path: path, source: source))
            }
        }
        var discovery = LocalCodexExecutableDiscovery(executables: executables, resolvedConfiguredPath: configuredCandidates.first {
            FileManager.default.isExecutableFile(atPath: $0)
        })
        discovery.executablesWithoutVersions = unversioned
        return discovery
    }

    private func resolvedPaths(for commandOrPath: String) -> [String] {
        if commandOrPath.contains("/") {
            return [NSString(string: commandOrPath).expandingTildeInPath]
        }
        return Self.capture(
            executableURL: URL(fileURLWithPath: "/usr/bin/which"),
            arguments: ["-a", commandOrPath],
            timeoutSeconds: 1
        )?
        .split(whereSeparator: \.isNewline)
        .map(String.init) ?? []
    }

    private static func capture(
        executableURL: URL,
        arguments: [String],
        timeoutSeconds: Int
    ) -> String? {
        let process = Process()
        let output = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output

        do {
            try process.run()
        } catch {
            return nil
        }

        let deadline = Date().addingTimeInterval(TimeInterval(timeoutSeconds))
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            return nil
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        guard data.count <= 64 * 1_024 else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func source(
        for path: String,
        configuredPath: String
    ) -> LocalCodexExecutableSource {
        if path.contains("/Codex.app/") {
            return .codexApp
        }
        if path.contains("/ChatGPT.app/") {
            return .chatGPTApp
        }
        if path.hasPrefix("/opt/homebrew/") || path.contains("/Homebrew/") {
            return .homebrew
        }
        if configuredPath.contains("/"),
           URL(fileURLWithPath: NSString(string: configuredPath).expandingTildeInPath)
            .standardizedFileURL.path == path
        {
            return .custom
        }
        return .commandLine
    }

    private static var knownApplicationPaths: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/Codex.app/Contents/MacOS/codex",
            "\(home)/Applications/Codex.app/Contents/Resources/codex",
            "\(home)/Applications/Codex.app/Contents/MacOS/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            "\(home)/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        ]
    }
}
