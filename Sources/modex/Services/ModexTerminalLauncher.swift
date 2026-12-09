import Darwin
import Foundation
import ModexCore

enum ModexTerminalLauncher {
    enum Mode { case interactive, signIn, claudeSignIn }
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

    static func launch(executable: URL, mode: Mode = .interactive) async throws -> Session {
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
                try open(launcher) { bundleID, url in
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

    static func open(_ launcher: URL, using openApplication: (String, URL) throws -> Bool) throws {
        // Launch Services resolves a bundle ID even if the app was moved out of Applications.
        for bundleID in ["com.googlecode.iterm2", "com.apple.Terminal"] {
            if try openApplication(bundleID, launcher) { return }
        }
        throw Failure.openFailed
    }

    static func script(executable: URL, directory: URL, pidFile: URL, mode: Mode) -> String {
        let arguments = mode == .claudeSignIn ? " auth login" : ""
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
