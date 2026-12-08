import Darwin
import Foundation

public struct AntigravityMonitor: Sendable {
    public enum InputError: Error, Equatable {
        case tooLarge, invalidStatus, invalidHook, invalidStore, busy
    }

    public static let maximumInputBytes = 256 * 1024
    private static let maximumStored = 48
    private static let maximumStoreBytes = 2 * 1024 * 1024
    public let directory: URL
    private let desktopBrain: URL

    public init(directory: URL? = nil, desktopBrain: URL? = nil) {
        let fm = FileManager.default
        self.directory = directory ?? fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Modex/Antigravity", directoryHint: .isDirectory)
        self.desktopBrain = desktopBrain ?? fm.homeDirectoryForCurrentUser
            .appending(path: ".gemini/antigravity/brain", directoryHint: .isDirectory)
    }

    public func captureStatus(_ data: Data, at now: Date = Date()) throws {
        guard data.count <= Self.maximumInputBytes else { throw InputError.tooLarge }
        let status = try JSONDecoder().decode(StatusPayload.self, from: data)
        guard status.product == "antigravity" else { throw InputError.invalidStatus }
        guard let id = status.conversationId ?? status.sessionId, !id.isEmpty else { return }
        guard let uuid = UUID(uuidString: id) else { throw InputError.invalidStatus }
        let context = status.contextWindow
        var observation = AntigravityObservation(conversationID: uuid, source: .cli, observedAt: now)
        observation.title = Self.label(status.conversationTitle)
        observation.workspace = Self.workspace(status.workspace?.projectDir ?? status.cwd)
        observation.model = Self.label(status.model?.displayName ?? status.model?.id)
        observation.effort = Self.label(status.model?.effort)
        observation.state = Self.label(status.agentState)
        observation.plan = Self.label(status.planTier)
        observation.inputTokens = Self.count(context?.totalInputTokens)
        observation.outputTokens = Self.count(context?.totalOutputTokens)
        observation.contextCapacity = Self.count(context?.contextWindowSize).flatMap { $0 > 0 ? $0 : nil }
        observation.contextUsedPercent = Self.number(context?.usedPercentage, maximum: 100)
        observation.lastInputTokens = Self.count(context?.currentUsage?.inputTokens)
        observation.lastOutputTokens = Self.count(context?.currentUsage?.outputTokens)
        observation.lastCacheReadTokens = Self.count(context?.currentUsage?.cacheReadInputTokens)
        observation.lastCacheWriteTokens = Self.count(context?.currentUsage?.cacheCreationInputTokens)
        if let quotas = status.quota {
            observation.quotas = quotas.keys.sorted().prefix(16).compactMap { key in
                guard let name = Self.label(key), name == key, let quota = quotas[key] else { return nil }
                let reset = quota.resetTime.flatMap(Self.isoDate)
                    ?? Self.number(quota.resetInSeconds, maximum: 366 * 24 * 60 * 60)
                        .map { now.addingTimeInterval($0) }
                let fraction = Self.number(quota.remainingFraction, maximum: 1)
                let amount = Self.number(quota.remainingAmount)
                guard fraction != nil || amount != nil || reset != nil || quota.disabled == true else { return nil }
                return .init(id: name, remainingFraction: fraction, remainingAmount: amount, resetAt: reset, disabled: quota.disabled)
            }
        }
        try save(observation)
    }

    public func captureDesktopHook(_ data: Data, at now: Date = Date()) throws {
        guard data.count <= Self.maximumInputBytes else { throw InputError.tooLarge }
        let hook = try JSONDecoder().decode(HookPayload.self, from: data)
        guard let id = UUID(uuidString: hook.conversationId) else { throw InputError.invalidHook }
        // Desktop, CLI, and IDE share global hooks. Use the documented Desktop
        // transcript root to distinguish them without reading any contents.
        guard let path = hook.transcriptPath,
              URL(filePath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
                .hasPrefix(desktopBrain.standardizedFileURL.path + "/") else { return }
        let state: String?
        switch hook.hookEventName {
        case "SessionStart": state = "initializing"
        case "PreInvocation": state = "working"
        case "Stop":
            if hook.terminationReason == "ERROR" { state = "error" }
            else if hook.terminationReason == "USER_CANCELED" { state = "cancelled" }
            else { state = hook.fullyIdle.map { $0 ? "idle" : "background" } }
        default: throw InputError.invalidHook
        }
        var observation = AntigravityObservation(conversationID: id, source: .desktop, observedAt: now)
        observation.model = Self.label(hook.modelName)
        observation.workspace = Self.workspace(hook.workspacePaths?.first ?? hook.cwd)
        observation.state = state
        try save(observation)
    }

    public func observations(for source: AntigravitySource) throws -> [AntigravityObservation] {
        let stored = try load(source)
        guard source == .desktop else { return stored }
        return desktopObservations(transcriptActivity: desktopTranscriptActivity(), stored: stored)
    }

    /// A visible Desktop view can reuse its discovered timestamps on frequent hook events.
    public func desktopObservations(transcriptActivity: [AntigravityObservation]) throws -> [AntigravityObservation] {
        try desktopObservations(transcriptActivity: transcriptActivity, stored: load(.desktop))
    }

    private func desktopObservations(transcriptActivity: [AntigravityObservation], stored: [AntigravityObservation]) -> [AntigravityObservation] {
        var merged = Dictionary(uniqueKeysWithValues: stored.map { ($0.conversationID, $0) })
        for transcript in transcriptActivity {
            if var hook = merged[transcript.conversationID] {
                if transcript.observedAt > hook.observedAt {
                    hook.observedAt = transcript.observedAt
                    hook.state = nil
                    merged[transcript.conversationID] = hook
                }
            } else { merged[transcript.conversationID] = transcript }
        }
        return Array(merged.values.sorted { $0.observedAt > $1.observedAt }.prefix(Self.maximumStored))
    }

    /// Observe atomic snapshot replacements while the provider view is visible.
    /// The initial event also covers a snapshot written before the watcher started.
    public func updates(for source: AntigravitySource) throws -> AsyncStream<Void> {
        try prepareDirectory(for: source)
        let fd = open(sourceDirectory(source).path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw InputError.invalidStore }
        let watcher = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write], queue: .global(qos: .utility))
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            watcher.setEventHandler { continuation.yield(()) }
            watcher.setCancelHandler { close(fd) }
            continuation.onTermination = { _ in watcher.cancel() }
            watcher.activate()
            continuation.yield(())
        }
    }

    public func desktopTranscriptActivity() -> [AntigravityObservation] {
        let fm = FileManager.default
        guard let entries = fm.enumerator(at: desktopBrain, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                        options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else { return [] }
        var latest: [AntigravityObservation] = []
        for case let entry as URL in entries {
            guard let id = UUID(uuidString: entry.lastPathComponent),
                  let kind = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  kind.isDirectory == true, kind.isSymbolicLink != true else { continue }
            let transcript = entry.appending(path: ".system_generated/logs/transcript.jsonl")
            guard let values = try? transcript.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true, let time = values.contentModificationDate else { continue }
            if latest.count == Self.maximumStored, let last = latest.last, last.observedAt >= time { continue }
            let item = AntigravityObservation(conversationID: id, source: .desktop, observedAt: time)
            let index = latest.firstIndex { $0.observedAt < time } ?? latest.endIndex
            latest.insert(item, at: index)
            if latest.count > Self.maximumStored { latest.removeLast() }
        }
        return latest
    }

    private func file(_ source: AntigravitySource) -> URL {
        sourceDirectory(source).appending(path: "snapshot-v1.json")
    }

    private func sourceDirectory(_ source: AntigravitySource) -> URL {
        directory.appending(path: source.rawValue, directoryHint: .isDirectory)
    }

    private func load(_ source: AntigravitySource) throws -> [AntigravityObservation] {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: file(source)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            return []
        }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.maximumStoreBytes + 1) ?? Data()
        guard data.count <= Self.maximumStoreBytes else { throw InputError.invalidStore }
        let observations = try JSONDecoder().decode([AntigravityObservation].self, from: data)
        guard observations.count <= Self.maximumStored, observations.allSatisfy({ $0.source == source }),
              Set(observations.map(\.id)).count == observations.count else {
            throw InputError.invalidStore
        }
        return observations
    }

    private func save(_ observation: AntigravityObservation) throws {
        try prepareDirectory(for: observation.source)
        let lockFile = sourceDirectory(observation.source).appending(path: ".snapshot.lock")
        let fd = open(lockFile.path, O_CREAT | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw InputError.invalidStore }
        defer { close(fd) }
        try lock(fd, for: observation.source)
        var observations = try load(observation.source)
        var next = observation
        if let i = observations.firstIndex(where: { $0.conversationID == observation.conversationID }) {
            let previous = observations[i]
            guard previous.observedAt <= observation.observedAt else { return }
            if observation.source == .desktop {
                next.model = next.model ?? previous.model
                next.workspace = next.workspace ?? previous.workspace
            }
            if next.observedAt.timeIntervalSince(previous.observedAt) < 30 {
                var comparable = next
                comparable.observedAt = previous.observedAt
                if comparable == previous { return }
            }
            observations.remove(at: i)
        }
        let index = observations.firstIndex { $0.observedAt < next.observedAt } ?? observations.endIndex
        observations.insert(next, at: index)
        if observations.count > Self.maximumStored { observations.removeLast() }
        let data = try JSONEncoder().encode(observations)
        try data.write(to: file(observation.source), options: .atomic)
    }

    private func prepareDirectory(for source: AntigravitySource) throws {
        try FileManager.default.createDirectory(at: sourceDirectory(source), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func lock(_ fd: Int32, for source: AntigravitySource) throws {
        for attempt in 0...10 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
            guard errno == EWOULDBLOCK, source == .desktop, attempt < 10 else { throw InputError.busy }
            usleep(10_000)
        }
    }

    private static func label(_ value: String?) -> String? {
        guard let value else { return nil }
        let scalars = value.unicodeScalars.lazy.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(160)
        let safe = String(String.UnicodeScalarView(Array(scalars))).trimmingCharacters(in: .whitespacesAndNewlines)
        return safe.isEmpty ? nil : safe
    }

    private static func workspace(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return label((path as NSString).lastPathComponent)
    }

    private static func count(_ value: Int?) -> Int? { value.flatMap { $0 >= 0 ? $0 : nil } }

    private static func number(_ value: Double?, maximum: Double = .greatestFiniteMagnitude) -> Double? {
        value.flatMap { $0.isFinite && $0 >= 0 && $0 <= maximum ? $0 : nil }
    }

    private static func isoDate(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let result = formatter.date(from: value) { return result }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}

private struct StatusPayload: Decodable {
    let product: String
    let sessionId: String?
    let conversationId: String?
    let conversationTitle: String?
    let cwd: String?
    let workspace: Workspace?
    let model: Model?
    let contextWindow: Context?
    let quota: [String: Bucket]?
    let agentState: String?
    let planTier: String?

    enum CodingKeys: String, CodingKey {
        case product, cwd, model, quota, workspace
        case sessionId = "session_id", conversationId = "conversation_id", conversationTitle = "conversation_title"
        case contextWindow = "context_window", agentState = "agent_state", planTier = "plan_tier"
    }

    struct Workspace: Decodable {
        let projectDir: String?
        enum CodingKeys: String, CodingKey { case projectDir = "project_dir" }
    }
    struct Model: Decodable {
        let id: String?
        let displayName: String?
        let effort: String?
        enum CodingKeys: String, CodingKey { case id, effort; case displayName = "display_name" }
    }
    struct Context: Decodable {
        let totalInputTokens: Int?
        let totalOutputTokens: Int?
        let contextWindowSize: Int?
        let usedPercentage: Double?
        let currentUsage: Usage?
        enum CodingKeys: String, CodingKey {
            case totalInputTokens = "total_input_tokens", totalOutputTokens = "total_output_tokens"
            case contextWindowSize = "context_window_size", usedPercentage = "used_percentage", currentUsage = "current_usage"
        }
    }
    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheReadInputTokens: Int?
        let cacheCreationInputTokens: Int?
        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens", outputTokens = "output_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens", cacheCreationInputTokens = "cache_creation_input_tokens"
        }
    }
    struct Bucket: Decodable {
        let remainingFraction: Double?
        let remainingAmount: Double?
        let resetTime: String?
        let resetInSeconds: Double?
        let disabled: Bool?
        enum CodingKeys: String, CodingKey {
            case disabled
            case remainingFraction = "remaining_fraction", remainingAmount = "remaining_amount"
            case resetTime = "reset_time", resetInSeconds = "reset_in_seconds"
        }
    }
}

private struct HookPayload: Decodable {
    let conversationId: String
    let hookEventName: String
    let modelName: String?
    let transcriptPath: String?
    let workspacePaths: [String]?
    let cwd: String?
    let fullyIdle: Bool?
    let terminationReason: String?
}
