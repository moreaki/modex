import Foundation

package enum ModexCLIVersion {
    package static func read(_ executable: URL) -> String? {
        guard let (data, status) = try? AntigravityQuotaService.readCLI(
            executable, arguments: ["--version"], timeout: 2, maximumBytes: 4_096
        ), status == 0 else { return nil }
        return parse(String(decoding: data, as: UTF8.self))
    }

    package static func parse(_ output: String) -> String? {
        for token in output.split(whereSeparator: \.isWhitespace).prefix(32) {
            let version = token.hasPrefix("v") ? token.dropFirst() : token
            let core = version.prefix { $0 != "-" && $0 != "+" }
            guard version.utf8.count <= 96, version.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || [43, 45, 46].contains($0)
            }), ModexApplicationVersion(string: String(core)) != nil else { continue }
            return String(version)
        }
        return nil
    }
}
