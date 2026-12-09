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

    func installation(in applicationDirectories: [URL] = [
        URL(filePath: "/Applications", directoryHint: .isDirectory),
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)
    ]) -> Installation? {
        for directory in applicationDirectories {
            let infoURL = directory.appending(path: "\(rawValue).app/Contents/Info.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  let info = try? PropertyListDecoder().decode(ApplicationInfo.self, from: data),
                  info.CFBundlePackageType == "APPL", bundleIDs.contains(info.CFBundleIdentifier) else { continue }
            let version = [info.CFBundleShortVersionString, info.CFBundleVersion].compactMap { raw -> String? in
                guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty, value.utf8.count <= 96,
                      !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                return value
            }.first
            return Installation(version: version)
        }
        return nil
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
