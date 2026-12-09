import Darwin
import Foundation

public struct AntigravityAccountQuota: Equatable, Sendable {
    public struct Bucket: Equatable, Identifiable, Sendable {
        public let id: String
        public let modelGroup: String?
        public let limit: String
        public let window: String?
        public let remainingFraction: Double?
        public let remainingAmount: Double?
        public let resetAt: Date?
        public let disabled: Bool?
    }

    public let observedAt: Date
    public let buckets: [Bucket]
}

/// An explicit, one-shot read through the official CLI's own authentication.
public struct AntigravityQuotaService: Sendable {
    public enum QuotaError: Error, Equatable, Sendable {
        case executableUnavailable
        case unsupportedVersion
        case launchFailed
        case timedOut
        case outputTooLarge
        case commandFailed(Int32)
        case invalidResponse
    }

    private static let minimumVersion = ModexApplicationVersion(major: 1, minor: 5, patch: 22)
    private let executableURL: URL?
    private let timeoutSeconds: TimeInterval

    public init(executableURL: URL? = nil) {
        self.init(executableURL: executableURL, timeoutSeconds: 10)
    }

    init(executableURL: URL?, timeoutSeconds: TimeInterval) {
        self.executableURL = executableURL
        self.timeoutSeconds = timeoutSeconds
    }

    public static func discoverExecutable() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appending(path: ".local/bin/agy"),
            URL(filePath: "/opt/homebrew/bin/agy"),
            URL(filePath: "/usr/local/bin/agy"),
        ].first(where: isExecutable)
    }

    public func fetch() async throws -> AntigravityAccountQuota {
        let operation = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            guard let executable = executableURL ?? Self.discoverExecutable(), Self.isExecutable(executable) else {
                throw QuotaError.executableUnavailable
            }
            let versionOutput = try Self.run(executable, arguments: ["--version"], timeout: 2, maximumBytes: 4_096)
            guard Self.isSupportedVersion(versionOutput) else { throw QuotaError.unsupportedVersion }
            let response = try Self.run(executable, arguments: ["usage", "--json"], timeout: timeoutSeconds,
                                        maximumBytes: 256 * 1_024)
            return try Self.decode(response, observedAt: Date())
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    private static func isExecutable(_ url: URL) -> Bool {
        url.isFileURL && FileManager.default.isExecutableFile(atPath: url.path)
            && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
    }

    private static func isSupportedVersion(_ data: Data) -> Bool {
        guard let output = String(data: data, encoding: .utf8) else { return false }
        for field in output.split(whereSeparator: \.isWhitespace) {
            let release = field.hasPrefix("v") ? field.dropFirst() : field[...]
            if let version = ModexApplicationVersion(string: String(release)) {
                return version >= minimumVersion
            }
        }
        return false
    }

    private static func run(_ executable: URL, arguments: [String], timeout: TimeInterval, maximumBytes: Int) throws -> Data {
        let (data, status) = try readCLI(executable, arguments: arguments, timeout: timeout, maximumBytes: maximumBytes)
        guard status == 0 else { throw QuotaError.commandFailed(status) }
        return data
    }

    package static func readCLI(_ executable: URL, arguments: [String], timeout: TimeInterval, maximumBytes: Int,
                                environment: [String: String]? = nil, terminateProcessGroup: Bool = false) throws -> (Data, Int32) {
        try Task.checkCancellation()
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        let home = FileManager.default.homeDirectoryForCurrentUser
        var childEnvironment = environment ?? ProcessInfo.processInfo.environment
        if childEnvironment["HOME"]?.isEmpty != false { childEnvironment["HOME"] = home.path }
        process.environment = childEnvironment
        process.currentDirectoryURL = home
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let reader = output.fileHandleForReading
        let writer = output.fileHandleForWriting
        defer { try? reader.close(); try? writer.close() }
        let fd = reader.fileDescriptor
        guard fcntl(fd, F_SETFL, O_NONBLOCK) != -1 else { throw QuotaError.launchFailed }
        do { try process.run() }
        catch { throw QuotaError.launchFailed }
        try? writer.close()
        let pid = process.processIdentifier
        let ownsProcessGroup = terminateProcessGroup && getpgid(pid) == pid
        var completed = false
        defer {
            if !completed && ownsProcessGroup { _ = kill(-pid, SIGKILL) }
            if process.isRunning {
                _ = kill(pid, SIGKILL)
                process.waitUntilExit()
            }
        }

        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8_192)
        var eof = false
        while true {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw QuotaError.timedOut }
            if eof {
                if !process.isRunning { break }
                Thread.sleep(forTimeInterval: min(remaining, 0.01))
                continue
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(50, (remaining * 1_000).rounded(.up))))
            if ready == -1, errno != EINTR { throw QuotaError.invalidResponse }
            guard ready > 0 else { continue }
            let bytesRead = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if bytesRead > 0 {
                guard result.count + bytesRead <= maximumBytes else { throw QuotaError.outputTooLarge }
                result.append(contentsOf: buffer.prefix(bytesRead))
            } else if bytesRead == 0 {
                eof = true
            } else if errno != EAGAIN, errno != EINTR {
                throw QuotaError.invalidResponse
            }
        }
        completed = true
        return (result, process.terminationStatus)
    }

    static func decode(_ output: Data, observedAt: Date) throws -> AntigravityAccountQuota {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: output),
              envelope.status == "SUCCESS", envelope.command.name == "usage"
        else { throw QuotaError.invalidResponse }

        let isoDate = ISO8601DateFormatter()
        let isoFractionalDate = ISO8601DateFormatter()
        isoFractionalDate.formatOptions.insert(.withFractionalSeconds)
        var seen: Set<String> = []
        var buckets: [AntigravityAccountQuota.Bucket] = []
        for group in envelope.command.data.groups {
            for wire in group.buckets ?? [] {
                guard let id = label(wire.id) else { continue }
                let fraction = wire.remainingFraction.flatMap { (0...1).contains($0) ? $0 : nil }
                let amount = wire.remainingAmount.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
                let reset = wire.resetTime.flatMap { isoDate.date(from: $0) ?? isoFractionalDate.date(from: $0) }
                    .flatMap { $0.timeIntervalSince1970 > 0 ? $0 : nil }
                guard fraction != nil || amount != nil || reset != nil || wire.disabled == true,
                      seen.insert(id).inserted else { continue }
                let window = label(wire.window)
                buckets.append(.init(id: id, modelGroup: label(group.name), limit: label(wire.name) ?? window ?? id,
                                     window: window, remainingFraction: fraction, remainingAmount: amount,
                                     resetAt: reset, disabled: wire.disabled))
            }
        }
        return AntigravityAccountQuota(observedAt: observedAt, buckets: buckets)
    }

    private static func label(_ value: String?) -> String? {
        guard let value else { return nil }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty, result.utf8.count <= 256,
              result.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return result
    }

    private struct Envelope: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [Group] }

        struct Group: Decodable {
            let name: String?
            let buckets: [WireBucket]?
        }

        struct WireBucket: Decodable {
            let id: String
            let name: String?
            let window: String?
            let remainingFraction: Double?
            let remainingAmount: Double?
            let resetTime: String?
            let disabled: Bool?

            enum CodingKeys: String, CodingKey {
                case id, name, window, disabled
                case remainingFraction = "remaining_fraction"
                case remainingAmount = "remaining_amount"
                case resetTime = "reset_time"
            }
        }
    }
}
