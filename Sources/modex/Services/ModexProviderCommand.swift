import Foundation
import ModexCore

enum ModexProviderCommand {
    private enum InputError: Error { case arguments, inputTooLarge }

    static var antigravity: AntigravityMonitor {
        AntigravityMonitor(directory: dataDirectory?.appending(path: "Antigravity", directoryHint: .isDirectory))
    }

    static var gemini: GeminiUsageStore {
        GeminiUsageStore(directory: dataDirectory?.appending(path: "Gemini", directoryHint: .isDirectory))
    }

    static var claude: ClaudeCodeMonitor {
        ClaudeCodeMonitor(directory: dataDirectory?.appending(path: "Claude", directoryHint: .isDirectory))
    }

    private static var dataDirectory: URL? {
        guard let path = ProcessInfo.processInfo.environment["MODEX_PROVIDER_DATA_DIR"], path.hasPrefix("/") else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    static func isProviderCommand(_ command: String?) -> Bool {
        guard let command else { return false }
        return ["--claude-status", "--antigravity-status", "--antigravity-desktop-hook", "--antigravity-report", "--antigravity-quota",
                "--gemini-import", "--gemini-report"].contains(command)
    }

    @discardableResult
    static func runIfRequested(_ arguments: [String]) async -> Bool {
        guard let command = arguments.first, isProviderCommand(command) else { return false }
        do {
            switch command {
            case "--claude-status":
                try claude.capture(readInput(maximumBytes: ClaudeCodeMonitor.maximumInputBytes))
            case "--antigravity-status":
                try antigravity.captureStatus(readInput(maximumBytes: AntigravityMonitor.maximumInputBytes))
            case "--antigravity-desktop-hook":
                defer { print(arguments.last == "stop" ? #"{"decision":"stop"}"# : "{}") }
                do { try antigravity.captureDesktopHook(readInput(maximumBytes: AntigravityMonitor.maximumInputBytes)) }
                catch { reportError("providers.captureFailed") }
            case "--antigravity-report":
                guard arguments.count == 2, let source = AntigravitySource(rawValue: arguments[1]) else { throw InputError.arguments }
                let observations = try antigravity.observations(for: source)
                let rows = observations.map { observation in
                    let title = ModexProviderPresentation.conversationTitle(observation)
                    let facts = ModexProviderPresentation.antigravityFields(observation) + ModexProviderPresentation.quotaFields(observation)
                    return ([title] + facts.map { "  \($0.label): \($0.value)" }).joined(separator: "\n")
                }
                printReport(source == .cli ? "providers.cli" : "providers.desktop", rows)
            case "--antigravity-quota":
                do {
                    let quota = try await AntigravityQuotaService().fetch()
                    let rows = ModexProviderPresentation.accountQuotaFields(quota).map { "\($0.label): \($0.value)" }
                    printReport("providers.quotaHeading", rows)
                    if quota.buckets.isEmpty { print(ModexStrings.text("providers.quotaUnavailable")) }
                } catch {
                    reportError(ModexProviderPresentation.antigravityQuotaErrorKey(error))
                    Foundation.exit(1)
                }
            case "--gemini-import":
                guard let project = value("--project", in: arguments), let id = value("--request-id", in: arguments),
                      !arguments.contains("--model") || value("--model", in: arguments) != nil else { throw InputError.arguments }
                let data = try readInput(maximumBytes: GeminiUsageStore.maximumResponseBytes)
                let imported = try gemini.importResponse(data: data, project: project, requestID: id, model: value("--model", in: arguments))
                print(ModexStrings.text(imported ? "providers.geminiImported" : "providers.geminiDuplicate"))
            case "--gemini-report":
                let rows = try gemini.snapshots().map { project in
                    ([project.project] + ModexProviderPresentation.geminiFields(project).map { "  \($0.label): \($0.value)" }).joined(separator: "\n")
                }
                printReport("providers.gemini", rows, scope: "providers.geminiScope")
            default: return false
            }
        } catch AntigravityMonitor.InputError.busy where command == "--antigravity-status" {
            // The next status update can deliver a new snapshot.
        } catch {
            let key: String
            switch error {
            case InputError.arguments: key = "providers.arguments"
            case InputError.inputTooLarge, AntigravityMonitor.InputError.tooLarge: key = "providers.inputTooLarge"
            default: key = command.hasSuffix("-report") ? "providers.loadFailed" : "providers.captureFailed"
            }
            reportError(key)
            Foundation.exit(1)
        }
        return true
    }

    private static func printReport(_ heading: String, _ rows: [String], scope: String? = nil) {
        print(ModexStrings.text(heading))
        if let scope { print(ModexStrings.text(scope)) }
        print(rows.isEmpty ? ModexStrings.text("providers.empty") : rows.joined(separator: "\n\n"))
    }

    private static func reportError(_ key: String) {
        FileHandle.standardError.write(Data("modex: \(ModexStrings.text(key))\n".utf8))
    }

    private static func value(_ option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1),
              !arguments[index + 1].hasPrefix("--") else { return nil }
        return arguments[index + 1]
    }

    private static func readInput(maximumBytes: Int) throws -> Data {
        var payload = Data()
        while payload.count <= maximumBytes {
            let limit = min(64 * 1024, maximumBytes + 1 - payload.count)
            guard let chunk = try FileHandle.standardInput.read(upToCount: limit), !chunk.isEmpty else { return payload }
            payload.append(chunk)
        }
        throw InputError.inputTooLarge
    }
}
