import Foundation

enum ModexClaudeDesktopDiscovery {
    private struct ApplicationInfo: Decodable {
        let CFBundleIdentifier: String
        let CFBundlePackageType: String
    }

    static func isInstalled(in applicationDirectories: [URL] = [
        URL(filePath: "/Applications", directoryHint: .isDirectory),
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications", directoryHint: .isDirectory)
    ]) -> Bool {
        applicationDirectories.contains { directory in
            let infoURL = directory.appending(path: "Claude.app/Contents/Info.plist")
            guard let data = try? Data(contentsOf: infoURL),
                  let info = try? PropertyListDecoder().decode(ApplicationInfo.self, from: data) else { return false }
            return info.CFBundleIdentifier == "com.anthropic.claudefordesktop" && info.CFBundlePackageType == "APPL"
        }
    }
}
