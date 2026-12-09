import CryptoKit
import Darwin
import Foundation
import ModexCore

enum ModexProviderSetup: String, Sendable {
    case antigravity, claude

    var titleKey: String { self == .antigravity ? "providers.cli" : "providers.versions.claudeCLI" }
    var guide: URL {
        URL(string: self == .antigravity ? "https://antigravity.google/docs/cli/tutorial/" : "https://code.claude.com/docs/en/setup")!
    }

    func executable(claudePath: String) -> URL? {
        switch self {
        case .antigravity: AntigravityQuotaService.discoverExecutable()
        case .claude: ClaudeCodeMonitor.discoverExecutable(configuredPath: claudePath)
        }
    }

    enum Failure: Error { case install, verification, terminal }

    func installedVersionAfterTimeout(claudePath: String) async -> String? {
        await Task.detached(priority: .utility) {
            executable(claudePath: claudePath).flatMap(ModexCLIVersion.read)
        }.value
    }

    enum InstallPhase: String, Sendable {
        case downloading, checkingRelease, installing, checkingVersion

        var labelKey: String { "providers.setup.phase.\(rawValue)" }
    }

    struct InstallBudget: Equatable, Sendable {
        static let limit: TimeInterval = 360
        let deadline: TimeInterval

        init(start: TimeInterval = ProcessInfo.processInfo.systemUptime) {
            deadline = start + Self.limit
        }

        func remaining(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TimeInterval {
            max(0, deadline - time)
        }

        func timeout(cappedAt cap: TimeInterval) throws -> TimeInterval {
            try Task.checkCancellation()
            let remaining = remaining()
            guard remaining > 0 else { throw AntigravityQuotaService.QuotaError.timedOut }
            return min(cap, remaining)
        }
    }

    func install(budget: InstallBudget, onPhase: @escaping @MainActor @Sendable (InstallPhase) -> Void) async throws -> String {
        let worker = Task.detached(priority: .utility) {
            if let installed = executable(claudePath: "") {
                await onPhase(.checkingVersion)
                return try Self.installedVersion(installed, budget: budget)
            }
            let directory = try Self.privateDirectory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            await onPhase(.downloading)
            switch self {
            case .antigravity: try await Self.installAntigravity(in: directory, budget: budget, onPhase: onPhase)
            case .claude: try await Self.installClaude(in: directory, budget: budget, onPhase: onPhase)
            }
            await onPhase(.checkingVersion)
            guard let installed = executable(claudePath: "") else { throw Failure.verification }
            return try Self.installedVersion(installed, budget: budget)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    private static func installedVersion(_ executable: URL, budget: InstallBudget) throws -> String {
        let (data, status) = try AntigravityQuotaService.readCLI(executable, arguments: ["--version"],
            timeout: budget.timeout(cappedAt: 2), maximumBytes: 4_096, terminateProcessGroup: true)
        guard status == 0, let version = ModexCLIVersion.parse(String(decoding: data, as: UTF8.self)) else {
            throw Failure.verification
        }
        return version
    }

    struct SignInSession: Sendable {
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

    func openSignIn(executable: URL) async throws -> SignInSession {
        let worker = Task.detached(priority: .utility) {
            guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.terminal }
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "Modex/SignIn", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let id = UUID().uuidString
            let launcher = base.appending(path: "\(rawValue)-sign-in-\(id).command")
            let pidFile = base.appending(path: "\(id).pid")
            do {
                try Data(signInScript(executable: executable, directory: base, pidFile: pidFile).utf8)
                    .write(to: launcher, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
                try Self.run("/usr/bin/open", ["-b", "com.apple.Terminal", launcher.path], timeout: 8)
            } catch {
                try? FileManager.default.removeItem(at: launcher)
                throw Failure.terminal
            }
            return SignInSession(launcher: launcher, pidFile: pidFile)
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func signInScript(executable: URL, directory: URL, pidFile: URL) -> String {
        let arguments = self == .claude ? " auth login" : ""
        return """
        #!/bin/sh
        cd \(Self.shellQuote(directory.path)) || exit 1
        umask 077
        pid_file=\(Self.shellQuote(pidFile.path))
        printf '%s\\n' "$$" > "$pid_file" || exit 1
        trap '/bin/rm -f -- "$pid_file"' EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
        /bin/rm -f -- "$0"
        \(Self.shellQuote(executable.path))\(arguments)

        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func privateDirectory(in parent: URL) throws -> URL {
        let directory = parent.appending(path: "modex-install-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }

    struct AntigravityRelease: Decodable {
        let url: URL
        let sha512: String

        var isSupported: Bool {
            url.scheme == "https" && url.host == "storage.googleapis.com" && url.user == nil && url.password == nil
                && url.port == nil && url.path.hasPrefix("/antigravity-public/antigravity-cli/")
                && url.path.hasSuffix(".tar.gz") && sha512.utf8.count == 128
                && sha512.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    private static func installAntigravity(in directory: URL, budget: InstallBudget,
                                           onPhase: @MainActor @Sendable (InstallPhase) -> Void) async throws {
        #if arch(arm64)
        let platform = "darwin_arm64"
        #else
        let platform = "darwin_amd64"
        #endif
        let manifest = "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/\(platform).json"
        let metadata = directory.appending(path: "release.json")
        try download(manifest, to: metadata, maximumBytes: 32_768, budget: budget)
        let release = try JSONDecoder().decode(AntigravityRelease.self, from: Data(contentsOf: metadata))
        guard release.isSupported else { throw Failure.verification }
        let archive = directory.appending(path: "agy.tar.gz")
        try download(release.url.absoluteString, to: archive, maximumBytes: 512 * 1024 * 1024, budget: budget)
        await onPhase(.checkingRelease)
        try verifyArchive(archive, release: release, budget: budget)
        try run("/usr/bin/tar", ["-xzf", archive.path, "-C", directory.path, "antigravity"], timeout: budget.timeout(cappedAt: 35))
        let binary = directory.appending(path: "antigravity")
        guard (try? binary.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile) == true,
              (try? binary.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { throw Failure.verification }
        do {
            try run("/usr/bin/codesign", ["--verify", "--strict",
                    "-R=anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\" and notarized", binary.path],
                    timeout: budget.timeout(cappedAt: 30))
        } catch Failure.install { throw Failure.verification }
        await onPhase(.installing)
        _ = try budget.timeout(cappedAt: 1)
        let bin = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: binary, to: bin.appending(path: "agy"))
    }

    private static func installClaude(in directory: URL, budget: InstallBudget,
                                      onPhase: @MainActor @Sendable (InstallPhase) -> Void) async throws {
        let script = directory.appending(path: "claude-install.sh")
        // The vendor's documented installer redirects to this Anthropic release endpoint.
        try download("https://downloads.claude.ai/claude-code-releases/bootstrap.sh", to: script,
                     maximumBytes: 256 * 1024, budget: budget)
        let environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": directory.path]
        await onPhase(.installing)
        try run("/bin/bash", [script.path, "stable"], timeout: budget.timeout(cappedAt: 180), environment: environment)
    }

    private static func download(_ url: String, to destination: URL, maximumBytes: Int, budget: InstallBudget) throws {
        try run("/usr/bin/curl", ["-q", "--fail", "--silent", "--show-error", "--proto", "=https",
                "--connect-timeout", "10", "--max-filesize", String(maximumBytes),
                "--output", destination.path, url], timeout: budget.timeout(cappedAt: 125))
    }

    static func verifyArchive(_ url: URL, release: AntigravityRelease, budget: InstallBudget = .init()) throws {
        guard release.isSupported else { throw Failure.verification }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA512()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            _ = try budget.timeout(cappedAt: 1)
            hash.update(data: bytes)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == release.sha512 else { throw Failure.verification }
    }

    private static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                            environment: [String: String]? = nil) throws {
        let (_, status) = try AntigravityQuotaService.readCLI(URL(filePath: path), arguments: arguments,
                                                             timeout: timeout, maximumBytes: 64 * 1024,
                                                             environment: environment, terminateProcessGroup: true)
        guard status == 0 else { throw Failure.install }
    }
}
