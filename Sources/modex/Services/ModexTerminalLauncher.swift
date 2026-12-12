import Darwin
import Foundation
import ModexCore

enum ModexTerminalApp: String, CaseIterable, Sendable {
    case iTerm2, terminal

    var bundleID: String {
        switch self {
        case .iTerm2: "com.googlecode.iterm2"
        case .terminal: "com.apple.Terminal"
        }
    }

    var titleKey: String { "config.terminalApp.\(rawValue)" }

    static func installed() async -> Set<Self> {
        await Task.detached(priority: .utility) {
            let files = FileManager.default
            let directories = [URL(filePath: "/Applications"), URL(filePath: "/System/Applications/Utilities"),
                               files.homeDirectoryForCurrentUser.appending(path: "Applications")]
            var result = Set(directories.flatMap {
                (try? files.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            }.compactMap(Self.detect))
            for app in allCases where !result.contains(app) {
                let query = "kMDItemCFBundleIdentifier == '\(app.bundleID)'"
                if let (data, status) = try? AntigravityQuotaService.readCLI(URL(filePath: "/usr/bin/mdfind"),
                    arguments: ["-0", query], timeout: 2, maximumBytes: 32 * 1024), status == 0,
                   String(decoding: data, as: UTF8.self).split(separator: "\0").contains(where: {
                       Self.detect(URL(filePath: String($0))) == app
                   }) {
                    result.insert(app)
                }
            }
            return result
        }.value
    }

    static func detect(_ url: URL) -> Self? {
        guard url.pathExtension.lowercased() == "app", let bundle = Bundle(url: url),
              let executable = bundle.executableURL, FileManager.default.isExecutableFile(atPath: executable.path) else { return nil }
        return allCases.first { $0.bundleID == bundle.bundleIdentifier }
    }
}

enum ModexTerminalLauncher {
    enum Mode { case interactive, signIn, claudeSignIn, claudeConsole }
    enum Failure: Error { case invalidExecutable, openFailed }

    struct Session: Sendable {
        let launcher: URL
        let pidFile: URL
        let launchedAt = ProcessInfo.processInfo.systemUptime

        var isActive: Bool {
            if let data = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = Int32(data.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 1 {
                return kill(pid, 0) == 0 || errno == EPERM
            }
            return ProcessInfo.processInfo.systemUptime - launchedAt < 20
                && FileManager.default.fileExists(atPath: launcher.path)
        }
    }

    static func launch(executable: URL, mode: Mode = .interactive, preferredApp: ModexTerminalApp = .iTerm2) async throws -> Session {
        let worker = Task.detached(priority: .utility) {
            let files = FileManager.default
            guard executable.isFileURL, files.isExecutableFile(atPath: executable.path),
                  (try? executable.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false else {
                throw Failure.invalidExecutable
            }
            let base = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true).appending(path: "Modex/CLI", directoryHint: .isDirectory)
            try files.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let id = UUID().uuidString
            let launcher = base.appending(path: "\(executable.lastPathComponent)-\(id).command")
            let pidFile = base.appending(path: "\(id).pid")
            let directory = mode == .interactive ? files.homeDirectoryForCurrentUser : base
            do {
                try Data(script(executable: executable, directory: directory, pidFile: pidFile, mode: mode).utf8)
                    .write(to: launcher, options: .withoutOverwriting)
                try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
                try open(launcher, preferredApp: preferredApp) { bundleID, url in
                    let (_, status) = try AntigravityQuotaService.readCLI(URL(filePath: "/usr/bin/open"),
                        arguments: ["-b", bundleID, url.path], timeout: 8, maximumBytes: 4096)
                    return status == 0
                }
            } catch {
                try? files.removeItem(at: launcher)
                throw error
            }
            return Session(launcher: launcher, pidFile: pidFile)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    static func open(_ launcher: URL, preferredApp: ModexTerminalApp = .iTerm2,
                     using openApplication: (String, URL) throws -> Bool) throws {
        // Launch Services resolves a bundle ID even if the app was moved out of Applications.
        let fallback: ModexTerminalApp = preferredApp == .iTerm2 ? .terminal : .iTerm2
        for app in [preferredApp, fallback] {
            if try openApplication(app.bundleID, launcher) { return }
        }
        throw Failure.openFailed
    }

    static func script(executable: URL, directory: URL, pidFile: URL, mode: Mode) -> String {
        let arguments = switch mode {
        case .interactive, .signIn: ""
        case .claudeSignIn: " auth login --claudeai"
        case .claudeConsole: " auth login --console"
        }
        return """
        #!/bin/sh
        cd \(shellQuote(directory.path)) || exit 1
        umask 077
        pid_file=\(shellQuote(pidFile.path))
        printf '%s\\n' "$$" > "$pid_file" || exit 1
        trap '/bin/rm -f -- "$pid_file"' EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        /bin/rm -f -- "$0"
        \(shellQuote(executable.path))\(arguments)

        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
