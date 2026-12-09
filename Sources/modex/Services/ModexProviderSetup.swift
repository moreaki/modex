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

    func install() async throws -> String {
        let worker = Task.detached(priority: .utility) {
            if let installed = executable(claudePath: "") {
                guard let version = ModexCLIVersion.read(installed) else { throw Failure.verification }
                return version
            }
            let directory = try Self.privateDirectory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            switch self {
            case .antigravity: try Self.installAntigravity(in: directory)
            case .claude: try Self.installClaude(in: directory)
            }
            guard let installed = executable(claudePath: ""), let version = ModexCLIVersion.read(installed) else {
                throw Failure.verification
            }
            return version
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func openSignIn(executable: URL) async throws {
        let worker = Task.detached(priority: .utility) {
            guard executable.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.terminal }
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appending(path: "Modex/SignIn", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let launcher = base.appending(path: "\(UUID()).command")
            do {
                try Data(signInScript(executable: executable, directory: base).utf8).write(to: launcher, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
                try Self.run("/usr/bin/open", ["-b", "com.apple.Terminal", launcher.path], timeout: 8)
            } catch {
                try? FileManager.default.removeItem(at: launcher)
                throw Failure.terminal
            }
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    func signInScript(executable: URL, directory: URL) -> String {
        let arguments = self == .claude ? " auth login" : ""
        return """
        #!/bin/sh
        cd \(Self.shellQuote(directory.path)) || exit 1
        /bin/rm -f -- "$0"
        exec \(Self.shellQuote(executable.path))\(arguments)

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

    private static func installAntigravity(in directory: URL) throws {
        #if arch(arm64)
        let platform = "darwin_arm64"
        #else
        let platform = "darwin_amd64"
        #endif
        let manifest = "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/\(platform).json"
        let metadata = directory.appending(path: "release.json")
        try download(manifest, to: metadata, maximumBytes: 32_768)
        let release = try JSONDecoder().decode(AntigravityRelease.self, from: Data(contentsOf: metadata))
        guard release.isSupported else { throw Failure.verification }
        let archive = directory.appending(path: "agy.tar.gz")
        try download(release.url.absoluteString, to: archive, maximumBytes: 512 * 1024 * 1024)
        try verifyArchive(archive, release: release)
        try run("/usr/bin/tar", ["-xzf", archive.path, "-C", directory.path, "antigravity"], timeout: 35)
        let binary = directory.appending(path: "antigravity")
        guard (try? binary.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile) == true,
              (try? binary.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { throw Failure.verification }
        do {
            try run("/usr/bin/codesign", ["--verify", "--strict",
                    "-R=anchor apple generic and certificate leaf[subject.OU] = \"EQHXZ8M8AV\" and notarized", binary.path], timeout: 30)
        } catch { throw Failure.verification }
        let bin = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: binary, to: bin.appending(path: "agy"))
    }

    private static func installClaude(in directory: URL) throws {
        let script = directory.appending(path: "claude-install.sh")
        // The vendor's documented installer redirects to this Anthropic release endpoint.
        try download("https://downloads.claude.ai/claude-code-releases/bootstrap.sh", to: script, maximumBytes: 256 * 1024)
        let environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path,
                           "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": directory.path]
        try run("/bin/bash", [script.path, "stable"], timeout: 180, environment: environment)
    }

    private static func download(_ url: String, to destination: URL, maximumBytes: Int) throws {
        try run("/usr/bin/curl", ["-q", "--fail", "--silent", "--show-error", "--proto", "=https",
                "--connect-timeout", "10", "--max-time", "120", "--max-filesize", String(maximumBytes),
                "--output", destination.path, url], timeout: 125)
    }

    static func verifyArchive(_ url: URL, release: AntigravityRelease) throws {
        guard release.isSupported else { throw Failure.verification }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA512()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == release.sha512 else { throw Failure.verification }
    }

    private static func run(_ path: String, _ arguments: [String], timeout: TimeInterval,
                            environment: [String: String]? = nil) throws {
        let (_, status) = try AntigravityQuotaService.readCLI(URL(filePath: path), arguments: arguments,
                                                             timeout: timeout, maximumBytes: 64 * 1024,
                                                             environment: environment)
        guard status == 0 else { throw Failure.install }
    }
}
