import CryptoKit
import Foundation
import SQLite3

public enum GeminiUsageImportError: Error, Equatable, Sendable {
    case responseTooLarge
    case invalidProject
    case invalidRequestID
    case invalidModel
    case invalidObservationTime
    case invalidResponse
    case unsupportedSchema(Int32)
    case storageFailure(Int32)
}

/// A versioned, offline store of reported Gemini counters. Each operation owns
/// its connection, so an import from a separate process remains transactional.
public struct GeminiUsageStore: Sendable {
    public static let maximumResponseBytes = 4 * 1_024 * 1_024
    public static let maximumRetainedRequests = 5_000
    public static let schemaVersion: Int32 = 1
    public let databaseURL: URL

    public init(directory: URL? = nil) {
        let directory = directory ?? URL.applicationSupportDirectory.appending(path: "Modex/Gemini", directoryHint: .isDirectory)
        databaseURL = directory.appending(path: "gemini-usage.sqlite", directoryHint: .notDirectory)
    }

    /// Imports a response or its usage object. A stable request identifier is
    /// required and deduplication applies within the retained sample window.
    @discardableResult
    public func importResponse(
        data: Data,
        project: String,
        requestID: String,
        model: String? = nil,
        observedAt: Date = Date()
    ) throws -> Bool {
        guard data.count <= Self.maximumResponseBytes else { throw GeminiUsageImportError.responseTooLarge }
        guard Self.validIdentifier(project) else { throw GeminiUsageImportError.invalidProject }
        guard !requestID.isEmpty, requestID.utf8.count <= 512,
              requestID.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { throw GeminiUsageImportError.invalidRequestID }
        if let model, !Self.validIdentifier(model) { throw GeminiUsageImportError.invalidModel }
        guard observedAt.timeIntervalSince1970.isFinite else { throw GeminiUsageImportError.invalidObservationTime }
        guard let response = try? JSONDecoder().decode(GeminiUsageResponse.self, from: data) else {
            throw GeminiUsageImportError.invalidResponse
        }

        let reportedModel = response.model.flatMap { Self.validIdentifier($0) ? $0 : nil }
        let requestDigest = SHA256.hash(data: Data(requestID.utf8))
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let database = try Connection(url: databaseURL, readOnly: false)
        return try database.transaction {
            if try database.readSchemaVersion() == 0 {
                try database.execute(Self.createSchema)
                try database.execute("PRAGMA user_version = \(Self.schemaVersion)")
            }

            let inserted = try database.withStatement("""
                INSERT INTO gemini_response (
                    project, request_digest, observed_at, model, input_tokens, output_tokens,
                    cached_input_tokens, thinking_tokens, tool_use_tokens, total_tokens
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(project, request_digest) DO NOTHING
                """) { statement in
                try database.check(sqlite3_bind_text(statement, 1, project, -1, Connection.transient))
                try requestDigest.withUnsafeBytes { bytes in
                    try database.check(sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), Connection.transient))
                }
                try database.check(sqlite3_bind_double(statement, 3, observedAt.timeIntervalSince1970))
                try database.bind(model ?? reportedModel, to: statement, at: 4)
                for (offset, count) in response.counters.values.enumerated() {
                    let index = Int32(offset + 5)
                    let code = count.map { sqlite3_bind_int64(statement, index, Int64($0)) }
                        ?? sqlite3_bind_null(statement, index)
                    try database.check(code)
                }
                try database.check(sqlite3_step(statement), expected: SQLITE_DONE)
                return sqlite3_changes(database.handle) != 0
            }
            if inserted {
                try database.execute("""
                    DELETE FROM gemini_response WHERE sequence <= (
                        SELECT sequence FROM gemini_response ORDER BY sequence DESC
                        LIMIT 1 OFFSET \(Self.maximumRetainedRequests)
                    )
                    """)
            }
            return inserted
        }
    }

    public func snapshots() throws -> [GeminiProjectUsage] {
        guard FileManager.default.fileExists(atPath: databaseURL.path) else { return [] }
        let database = try Connection(url: databaseURL, readOnly: true)
        // A new database can be visible before its first import commits.
        guard try database.readSchemaVersion() != 0 else { return [] }
        return try database.withStatement("""
            SELECT project, COUNT(*), MIN(observed_at), MAX(observed_at), GROUP_CONCAT(DISTINCT model),
                SUM(input_tokens), SUM(output_tokens), SUM(cached_input_tokens),
                SUM(thinking_tokens), SUM(tool_use_tokens), SUM(total_tokens),
                COUNT(input_tokens), COUNT(output_tokens), COUNT(cached_input_tokens),
                COUNT(thinking_tokens), COUNT(tool_use_tokens), COUNT(total_tokens)
            FROM gemini_response GROUP BY project ORDER BY MAX(observed_at) DESC, project
            """) { statement in
            var snapshots: [GeminiProjectUsage] = []
            while true {
                let code = sqlite3_step(statement)
                if code == SQLITE_DONE { return snapshots }
                try database.check(code, expected: SQLITE_ROW)
                guard let project = database.text(statement, at: 0) else {
                    throw GeminiUsageImportError.storageFailure(SQLITE_CORRUPT)
                }
                let models = database.text(statement, at: 4)?.split(separator: ",").map(String.init).sorted() ?? []
                let coverage = GeminiUsageCoverage(
                    inputTokens: Int(sqlite3_column_int64(statement, 11)),
                    outputTokens: Int(sqlite3_column_int64(statement, 12)),
                    cachedInputTokens: Int(sqlite3_column_int64(statement, 13)),
                    thinkingTokens: Int(sqlite3_column_int64(statement, 14)),
                    toolUseTokens: Int(sqlite3_column_int64(statement, 15)),
                    totalTokens: Int(sqlite3_column_int64(statement, 16))
                )
                snapshots.append(GeminiProjectUsage(
                    project: project,
                    requestCount: Int(sqlite3_column_int64(statement, 1)),
                    firstObservedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
                    observedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 3)),
                    models: models,
                    inputTokens: database.integer(statement, at: 5),
                    outputTokens: database.integer(statement, at: 6),
                    cachedInputTokens: database.integer(statement, at: 7),
                    thinkingTokens: database.integer(statement, at: 8),
                    toolUseTokens: database.integer(statement, at: 9),
                    totalTokens: database.integer(statement, at: 10),
                    coverage: coverage
                ))
            }
        }
    }

    private static func validIdentifier(_ value: String) -> Bool {
        let bytes = value.utf8
        return !bytes.isEmpty && bytes.count <= 128 && bytes.allSatisfy { byte in
            switch byte {
            case 45...58, 65...90, 95, 97...122: true // ASCII letters, digits, and -./:_
            default: false
            }
        }
    }

    private static let createSchema = """
        CREATE TABLE gemini_response (
            sequence INTEGER PRIMARY KEY,
            project TEXT NOT NULL,
            request_digest BLOB NOT NULL,
            observed_at REAL NOT NULL,
            model TEXT,
            input_tokens INTEGER,
            output_tokens INTEGER,
            cached_input_tokens INTEGER,
            thinking_tokens INTEGER,
            tool_use_tokens INTEGER,
            total_tokens INTEGER,
            UNIQUE(project, request_digest)
        )
        """

    private final class Connection {
        private static let busyTimeoutMilliseconds: Int32 = 1_500
        static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let handle: OpaquePointer

        init(url: URL, readOnly: Bool) throws {
            var handle: OpaquePointer?
            let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
            let code = sqlite3_open_v2(url.path, &handle, flags, nil)
            guard code == SQLITE_OK, let handle else {
                sqlite3_close(handle)
                throw GeminiUsageImportError.storageFailure(code)
            }
            self.handle = handle
            try check(sqlite3_busy_timeout(handle, Self.busyTimeoutMilliseconds))
        }

        deinit { sqlite3_close(handle) }

        func readSchemaVersion() throws -> Int32 {
            try withStatement("PRAGMA user_version") { statement in
                try check(sqlite3_step(statement), expected: SQLITE_ROW)
                let version = sqlite3_column_int(statement, 0)
                guard version == 0 || version == schemaVersion else {
                    throw GeminiUsageImportError.unsupportedSchema(version)
                }
                return version
            }
        }

        func transaction<Result>(_ body: () throws -> Result) throws -> Result {
            try execute("BEGIN IMMEDIATE TRANSACTION")
            do {
                let result = try body()
                try execute("COMMIT")
                return result
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }

        func execute(_ sql: String) throws {
            try check(sqlite3_exec(handle, sql, nil, nil, nil))
        }

        func withStatement<Result>(_ sql: String, _ body: (OpaquePointer) throws -> Result) throws -> Result {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            try check(sqlite3_prepare_v2(handle, sql, -1, &statement, nil))
            guard let statement else { throw GeminiUsageImportError.storageFailure(SQLITE_MISUSE) }
            return try body(statement)
        }

        func bind(_ value: String?, to statement: OpaquePointer, at index: Int32) throws {
            if let value {
                try check(sqlite3_bind_text(statement, index, value, -1, Self.transient))
            } else {
                try check(sqlite3_bind_null(statement, index))
            }
        }

        func text(_ statement: OpaquePointer, at index: Int32) -> String? {
            sqlite3_column_text(statement, index).map { String(cString: $0) }
        }

        func integer(_ statement: OpaquePointer, at index: Int32) -> Int? {
            guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
            return Int(sqlite3_column_int64(statement, index))
        }

        func check(_ code: Int32, expected: Int32 = SQLITE_OK) throws {
            guard code == expected else { throw GeminiUsageImportError.storageFailure(code) }
        }
    }
}
