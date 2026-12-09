import Foundation

public struct ClaudeCodeMonitor: Sendable {
    public struct Observation: Codable, Equatable, Sendable {
        public struct Window: Codable, Equatable, Sendable {
            public let remainingPercent: Double
            public let resetAt: Date?

            public func isCurrent(at date: Date) -> Bool {
                resetAt.map { $0 > date } ?? true
            }
        }

        public let sessionID: UUID
        public let observedAt: Date
        public let model: String?
        public let contextUsedPercent: Double?
        public let fiveHour: Window?
        public let sevenDay: Window?

        public func isStale(at date: Date) -> Bool {
            date.timeIntervalSince(observedAt) >= 15 * 60
        }
    }

    public struct SignIn: Equatable, Sendable {
        public let loggedIn: Bool
        public let method: Method?

        public enum Method: String, Decodable, Sendable {
            case none, subscription = "claude.ai", oauth = "oauth_token"
            case apiKey = "api_key", keyHelper = "api_key_helper", thirdParty = "third_party"
        }
    }

    public enum InputError: Error { case tooLarge, invalidSample, invalidSignIn }

    public static let maximumInputBytes = 256 * 1024
    private static let maximumSnapshotBytes = 4 * 1024
    private let directory: URL

    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Modex/Claude", directoryHint: .isDirectory)
    }

    private var snapshotURL: URL { directory.appending(path: "status-v1.json") }

    public static func discoverExecutable(configuredPath: String = "") -> URL? {
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let pathEntries = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        let candidates: [URL]
        if !configuredPath.isEmpty {
            let expanded = (configuredPath as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return nil }
            candidates = [URL(filePath: expanded)]
        } else {
            candidates = [home.appending(path: ".local/bin/claude"), URL(filePath: "/opt/homebrew/bin/claude"),
                          URL(filePath: "/usr/local/bin/claude")]
                + pathEntries.filter { $0.hasPrefix("/") }.map { URL(filePath: String($0)).appending(path: "claude") }
        }
        return candidates.first { url in
            files.isExecutableFile(atPath: url.path)
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
        }
    }

    public static func checkSignIn(executable: URL) async throws -> SignIn {
        let task = Task.detached(priority: .utility) {
            let (data, status) = try AntigravityQuotaService.readCLI(
                executable, arguments: ["auth", "status"], timeout: 5, maximumBytes: 16 * 1024
            )
            return try decodeSignIn(data, status: status)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func decodeSignIn(_ data: Data, status: Int32) throws -> SignIn {
        struct Payload: Decodable {
            let loggedIn: Bool
            let authMethod: String?
        }
        guard [0, 1].contains(status), let result = try? JSONDecoder().decode(Payload.self, from: data),
              result.loggedIn == (status == 0) else { throw InputError.invalidSignIn }
        return .init(loggedIn: result.loggedIn, method: result.authMethod.flatMap(SignIn.Method.init(rawValue:)))
    }

    public func capture(_ data: Data, at date: Date = Date()) throws {
        guard data.count <= Self.maximumInputBytes else { throw InputError.tooLarge }
        let payload = try JSONDecoder().decode(StatusPayload.self, from: data)
        guard let id = UUID(uuidString: payload.sessionID) else { throw InputError.invalidSample }
        let model = payload.model?.displayName.flatMap { name -> String? in
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && trimmed.utf8.count <= 128
                && !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? trimmed : nil
        }
        let context = payload.context?.usedPercentage.flatMap { (0...100).contains($0) ? $0 : nil }
        let fiveHour = payload.limits?.fiveHour?.observation(at: date)
        let sevenDay = payload.limits?.sevenDay?.observation(at: date)
        // Claude can invoke the status line before the first model response.
        guard context != nil || fiveHour != nil || sevenDay != nil else { return }
        let sample = Observation(sessionID: id, observedAt: date, model: model, contextUsedPercent: context,
                                 fiveHour: fiveHour, sevenDay: sevenDay)
        let encoded = try JSONEncoder().encode(sample)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try encoded.write(to: snapshotURL, options: .atomic)
    }

    public func latest() throws -> Observation? {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return nil }
        let file = try FileHandle(forReadingFrom: snapshotURL)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maximumSnapshotBytes + 1) ?? Data()
        guard data.count <= Self.maximumSnapshotBytes else { throw InputError.tooLarge }
        return try JSONDecoder().decode(Observation.self, from: data)
    }

    private struct StatusPayload: Decodable {
        let sessionID: String
        let model: Model?
        let context: Context?
        let limits: Limits?

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id", model, context = "context_window", limits = "rate_limits"
        }

        struct Model: Decodable {
            let displayName: String?
            enum CodingKeys: String, CodingKey { case displayName = "display_name" }
        }
        struct Context: Decodable {
            let usedPercentage: Double?
            enum CodingKeys: String, CodingKey { case usedPercentage = "used_percentage" }
        }
        struct Limits: Decodable {
            let fiveHour: Window?
            let sevenDay: Window?
            enum CodingKeys: String, CodingKey { case fiveHour = "five_hour", sevenDay = "seven_day" }
        }
        struct Window: Decodable {
            let usedPercentage: Double?
            let resetEpoch: Double?
            enum CodingKeys: String, CodingKey { case usedPercentage = "used_percentage", resetEpoch = "resets_at" }

            func observation(at date: Date) -> Observation.Window? {
                guard let usedPercentage, (0...100).contains(usedPercentage) else { return nil }
                let resetAt = resetEpoch.flatMap { $0.isFinite && $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
                let window = Observation.Window(remainingPercent: 100 - usedPercentage, resetAt: resetAt)
                return window.isCurrent(at: date) ? window : nil
            }
        }
    }
}
