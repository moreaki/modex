import CoreServices
import Darwin
import Foundation

enum ModexProviderDesktopDiscovery: String, CaseIterable, Sendable {
    case codex = "Codex", chatGPT = "ChatGPT", antigravity = "Antigravity", claude = "Claude"

    struct Installation: Equatable, Sendable {
        let version: String?
    }

    private struct ApplicationInfo: Decodable {
        let CFBundleIdentifier: String
        let CFBundlePackageType: String
        let CFBundleShortVersionString: String?
        let CFBundleVersion: String?
    }

    static let applicationDirectories = [
        URL(filePath: "/Applications", directoryHint: .isDirectory),
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)
    ]

    func installation(in applicationDirectories: [URL] = Self.applicationDirectories) -> Installation? {
        locate(in: applicationDirectories)?.installation
    }

    private func locate(in applicationDirectories: [URL]) -> (url: URL, installation: Installation)? {
        for directory in applicationDirectories {
            let url = directory.appending(path: "\(rawValue).app", directoryHint: .isDirectory)
            let infoURL = url.appending(path: "Contents/Info.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  let info = try? PropertyListDecoder().decode(ApplicationInfo.self, from: data),
                  info.CFBundlePackageType == "APPL", bundleIDs.contains(info.CFBundleIdentifier) else { continue }
            let version = [info.CFBundleShortVersionString, info.CFBundleVersion].compactMap { raw -> String? in
                guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty, value.utf8.count <= 96,
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                return value
            }.first
            return (url, Installation(version: version))
        }
        return nil
    }

    struct ClaudeDesktop: Equatable, Sendable {
        let version: String?
        let lastOpened: Date?
        let running: Bool?
    }

    static func claudeDesktop(in directories: [URL] = applicationDirectories) -> ClaudeDesktop? {
        guard let app = claude.locate(in: directories) else { return nil }
        // Spotlight can return a file timestamp even for a never-opened bundle.
        let item = NSMetadataItem(url: app.url)
        let uses = item?.value(forAttribute: "kMDItemUseCount") as? Int ?? 0
        let lastOpened = uses > 0 ? item?.value(forAttribute: kMDItemLastUsedDate as String) as? Date : nil
        let executable = app.url.appending(path: "Contents/MacOS/Claude")
        return ClaudeDesktop(version: app.installation.version, lastOpened: lastOpened,
                             running: isRunning(executable: executable))
    }

    // Match the main executable, not the similarly named CLI or Electron helpers.
    static func isRunning(executable: URL) -> Bool? {
        let type = UInt32(PROC_UID_ONLY)
        let size = proc_listpids(type, getuid(), nil, 0)
        guard size > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(size) / MemoryLayout<pid_t>.stride + 32)
        let bytes = pids.withUnsafeMutableBytes { proc_listpids(type, getuid(), $0.baseAddress, Int32($0.count)) }
        guard bytes > 0 else { return nil }
        let target = executable.resolvingSymlinksInPath()
        let name = target.lastPathComponent
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        var readable = true
        for pid in pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride) where pid > 0 {
            let length = proc_name(pid, &buffer, UInt32(buffer.count))
            guard length > 0, buffer.prefix(Int(length)).elementsEqual(name.utf8) else { continue }
            let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard count > 0 else { readable = false; continue }
            if buffer.prefix(Int(count)).elementsEqual(target.path.utf8) { return true }
        }
        return readable && Int(bytes) < pids.count * MemoryLayout<pid_t>.stride ? false : nil
    }

    private var bundleIDs: Set<String> {
        switch self {
        case .codex: ["com.openai.codex"]
        case .chatGPT: ["com.openai.codex", "com.openai.chat"]
        case .antigravity: ["com.google.antigravity"]
        case .claude: ["com.anthropic.claudefordesktop"]
        }
    }
}
