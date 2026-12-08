import Foundation

public enum CodexLocalHistoryScope: String, Equatable, Sendable {
    case allLocal
    case currentAccount
    case unavailable

    public var localizationKey: String { "historyScope.\(rawValue)" }
}

struct LocalCodexAccountHistoryService: Sendable {
    struct Allowlist: Sendable {
        let revision: UUID
        let pathsByThreadID: [String: String]
    }

    private struct AccountResponse: Decodable, Sendable {
        struct Account: Decodable, Sendable { let type: String }
        let account: Account?
    }

    private struct Page: Decodable, Sendable {
        struct Thread: Decodable, Sendable {
            let id: String
            let path: String?
        }
        let data: [Thread]
        let nextCursor: String?
    }

    let client: LocalCodexAppServerClient

    func fetch(configuration: ModexMonitorConfiguration) async throws -> Allowlist {
        let timeout = configuration.accountRateLimitsTimeoutSeconds
        let connection = try await client.accountHistoryConnection(
            executablePath: configuration.accountRateLimitsExecutablePath, timeoutSeconds: timeout
        )
        guard Self.supportsAccountHistory(userAgent: connection.userAgent),
              let path = connection.codexHome, path.hasPrefix("/"),
              URL(fileURLWithPath: path).resolvingSymlinksInPath().path ==
                configuration.codexHome.resolvingSymlinksInPath().path
        else { throw LocalCodexAppServerError.unavailable }

        // API-key accounts can receive unscoped results even with currentAccountOnly.
        let account: AccountResponse = try await client.accountHistoryRequest(
            "account/read", parameters: Data(#"{"refreshToken":false}"#.utf8),
            revision: connection.revision, timeoutSeconds: timeout
        )
        guard account.account?.type == "chatgpt" else { throw LocalCodexAppServerError.unavailable }

        var pathsByThreadID: [String: String] = [:]
        let archives = configuration.scannerConfiguration.includeArchivedSessions ? [false, true] : [false]
        for archived in archives {
            var cursor: String?
            var seenCursors: Set<String> = []
            repeat {
                let params = try JSONSerialization.data(withJSONObject: [
                    "cursor": cursor as Any? ?? NSNull(), "limit": 100, "archived": archived,
                    "currentAccountOnly": true, "useStateDbOnly": true, "sortKey": "recency_at",
                    // An empty array means every configured model provider, even if the
                    // default changed since the thread was created.
                    "modelProviders": [String](),
                    "sourceKinds": ["cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
                                    "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown"],
                ])
                let page: Page = try await client.accountHistoryRequest(
                    "thread/list", parameters: params, revision: connection.revision, timeoutSeconds: timeout
                )
                for thread in page.data {
                    guard let path = thread.path, path.hasPrefix("/") else { continue }
                    pathsByThreadID[thread.id] = URL(fileURLWithPath: path).standardizedFileURL.path
                }
                cursor = page.nextCursor
                if let cursor, !seenCursors.insert(cursor).inserted {
                    throw LocalCodexAppServerError.malformedResponse
                }
                try Task.checkCancellation()
            } while cursor != nil
        }
        guard await client.isCurrentAccountHistory(connection.revision) else {
            throw LocalCodexAppServerError.disconnected
        }
        return Allowlist(revision: connection.revision, pathsByThreadID: pathsByThreadID)
    }

    static func supportsAccountHistory(userAgent: String) -> Bool {
        // Added in the 0.168.0 stable App Server protocol (openai/codex #58918).
        // Older parsers may silently ignore an unknown currentAccountOnly field.
        let header = userAgent.split(separator: "(", maxSplits: 1).first ?? ""
        let prefixAndVersion = header.split(separator: "/", maxSplits: 1)
        guard prefixAndVersion.count == 2,
              ["modex", "codex desktop", "codex_cli_rs", "codex", "codex app server", "codex app-server"].contains(
                prefixAndVersion[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
              ),
              let version = ModexApplicationVersion(
                string: prefixAndVersion[1].trimmingCharacters(in: .whitespacesAndNewlines)
              )
        else { return false }
        return version >= ModexApplicationVersion(major: 0, minor: 168, patch: 0)
    }
}
