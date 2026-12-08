import Foundation
import SQLite3
import Testing
@testable import ModexCore

private let generateResponse = Data(#"""
    {
      "modelVersion":"gemini-3.8-flash",
      "candidates":[{"content":{"parts":[{"text":"private-response-content"}]}}],
      "usageMetadata":{"promptTokenCount":100,"candidatesTokenCount":20,"cachedContentTokenCount":80,
                       "thoughtsTokenCount":30,"toolUsePromptTokenCount":5,"totalTokenCount":155}
    }
    """#.utf8)

private func withGeminiStore(_ body: (GeminiUsageStore, URL) throws -> Void) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "modex-gemini-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    try body(GeminiUsageStore(directory: directory), directory)
}

@Test func geminiUsageImportsBothSchemasAndRetainsOnlyMetadata() throws {
    try withGeminiStore { store, directory in
        #expect(try store.snapshots().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let requestID = "private-request-identity"
        let later = Date(timeIntervalSince1970: 200)
        let earlier = Date(timeIntervalSince1970: 100)
        let interaction = Data(#"""
            {"event_type":"interaction.completed","interaction":{"model":"gemini-4-hydrogen",
            "usage":{"total_input_tokens":50,"total_cached_tokens":0,"total_thought_tokens":4,"total_tokens":67}}}
            """#.utf8)
        #expect(try store.importResponse(data: generateResponse, project: "one", requestID: requestID, observedAt: later))
        #expect(try !store.importResponse(data: interaction, project: "one", requestID: requestID))
        #expect(try store.importResponse(data: interaction, project: "one", requestID: "different", observedAt: earlier))
        #expect(try store.importResponse(data: interaction, project: "two", requestID: requestID, model: "override"))

        let reopened = GeminiUsageStore(directory: directory)
        let snapshots = try reopened.snapshots()
        let one = try #require(snapshots.first { $0.project == "one" })
        #expect(one.requestCount == 2)
        #expect(one.firstObservedAt == earlier)
        #expect(one.observedAt == later)
        #expect(one.models == ["gemini-3.8-flash", "gemini-4-hydrogen"])
        #expect(one.inputTokens == 150)
        #expect(one.outputTokens == 20)
        #expect(one.cachedInputTokens == 80)
        #expect(one.thinkingTokens == 34)
        #expect(one.toolUseTokens == 5)
        #expect(one.totalTokens == 222)
        #expect(one.coverage.inputTokens == 2)
        #expect(one.coverage.outputTokens == 1)
        #expect(one.coverage.cachedInputTokens == 2)
        #expect(one.coverage.toolUseTokens == 1)
        let two = try #require(snapshots.first { $0.project == "two" })
        #expect(two.requestCount == 1)
        #expect(two.models == ["override"])
        #expect(two.outputTokens == nil)
        #expect(two.coverage.outputTokens == 0)
        #expect(two.cachedInputTokens == 0)
        #expect(two.coverage.cachedInputTokens == 1)

        let database = try Data(contentsOf: store.databaseURL)
        #expect(database.range(of: Data("private-response-content".utf8)) == nil)
        #expect(database.range(of: Data(requestID.utf8)) == nil)
    }
}

@Test func geminiUsageRequiresReportedCountsAndRejectsStreamingPartials() throws {
    try withGeminiStore { store, _ in
        for invalidResponse in [
            "{}", #"{"usage":{}}"#, #"{"usageMetadata":{"promptTokenCount":null}}"#,
            #"{"total_tokens":-1}"#, #"{"total_tokens":true}"#, #"{"total_tokens":"50"}"#,
            #"{"total_tokens":1.5}"#, #"{"total_tokens":9223372036854775807}"#,
            #"{"total_tokens":100,"totalTokenCount":100}"#,
            #"{"event_type":"step.stop","usage":{"total_tokens":20}}"#,
            #"{"status":"in_progress","usage":{"total_tokens":20}}"#,
        ] {
            #expect(throws: GeminiUsageImportError.invalidResponse) {
                try store.importResponse(data: Data(invalidResponse.utf8), project: "one", requestID: "r")
            }
        }
        #expect(throws: GeminiUsageImportError.responseTooLarge) {
            try store.importResponse(data: Data(count: GeminiUsageStore.maximumResponseBytes + 1), project: "one", requestID: "r")
        }
        #expect(throws: GeminiUsageImportError.invalidProject) {
            try store.importResponse(data: generateResponse, project: "one\ntwo", requestID: "r")
        }
        #expect(throws: GeminiUsageImportError.invalidRequestID) {
            try store.importResponse(data: generateResponse, project: "one", requestID: "")
        }
        #expect(throws: GeminiUsageImportError.invalidModel) {
            try store.importResponse(data: generateResponse, project: "one", requestID: "r", model: "two,three")
        }
        #expect(throws: GeminiUsageImportError.invalidObservationTime) {
            try store.importResponse(data: generateResponse, project: "one", requestID: "r", observedAt: Date(timeIntervalSince1970: .infinity))
        }
        let bareUsage = Data(#"{"toolUsePromptTokenCount":0,"totalTokenCount":20}"#.utf8)
        #expect(try store.importResponse(data: bareUsage, project: "one", requestID: "r"))
        let response = Data(#"{"agent":"research-agent","usage":{"total_tokens":7}}"#.utf8)
        #expect(try store.importResponse(data: response, project: "one", requestID: "r2"))
        let project = try #require(store.snapshots().first)
        #expect(project.models == ["research-agent"])
        #expect(project.toolUseTokens == 0)
        #expect(project.coverage.toolUseTokens == 1)
        #expect(project.totalTokens == 27)
        #expect(project.inputTokens == nil)
    }
}

@Test func geminiStoreRejectsNewerSchemaWithoutModifyingIt() throws {
    try withGeminiStore { store, _ in
        try store.importResponse(data: generateResponse, project: "one", requestID: "r")
        var database: OpaquePointer?
        #expect(sqlite3_open(store.databaseURL.path, &database) == SQLITE_OK)
        let nextVersion = GeminiUsageStore.schemaVersion + 1
        #expect(sqlite3_exec(database, "PRAGMA user_version = \(nextVersion)", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_close(database) == SQLITE_OK)
        let versioned = try Data(contentsOf: store.databaseURL)

        #expect(throws: GeminiUsageImportError.unsupportedSchema(nextVersion)) { try store.snapshots() }
        #expect(throws: GeminiUsageImportError.unsupportedSchema(nextVersion)) {
            try store.importResponse(data: generateResponse, project: "one", requestID: "new")
        }
        #expect(try Data(contentsOf: store.databaseURL) == versioned)
    }
}

@Test func geminiStorePrunesOldestImportsAndKeepsNewestAcrossProjects() throws {
    try withGeminiStore { store, _ in
        try store.importResponse(data: generateResponse, project: "old", requestID: "first")
        var database: OpaquePointer?
        #expect(sqlite3_open(store.databaseURL.path, &database) == SQLITE_OK)
        let cap = GeminiUsageStore.maximumRetainedRequests
        defer { if let database { sqlite3_close(database) } }
        #expect(sqlite3_exec(database, """
            WITH RECURSIVE rows(i) AS (SELECT 2 UNION ALL SELECT i + 1 FROM rows WHERE i < \(cap))
            INSERT INTO gemini_response (project, request_digest, observed_at, total_tokens)
            SELECT 'bulk', CAST(i AS BLOB), 0, 1 FROM rows;
            """, nil, nil, nil) == SQLITE_OK)

        #expect(try store.importResponse(data: generateResponse, project: "new", requestID: "latest"))
        let snapshots = try store.snapshots()
        #expect(snapshots.count == 2)
        #expect(snapshots.first?.project == "new")
        #expect(snapshots.last?.requestCount == cap - 1)
        #expect(snapshots.reduce(0) { $0 + $1.requestCount } == cap)
        #expect(!snapshots.contains { $0.project == "old" })
    }
}

@Test func geminiConcurrentImportsDeduplicateTransactionally() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "modex-gemini-\(UUID())", directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = GeminiUsageStore(directory: directory)
    let added = try await withThrowingTaskGroup(of: Bool.self, returning: Int.self) { group in
        for _ in 0..<6 {
            group.addTask {
                try store.importResponse(data: generateResponse, project: "one", requestID: "same")
            }
        }
        var count = 0
        for try await didImport in group where didImport { count += 1 }
        return count
    }
    #expect(added == 1)
    #expect(try store.snapshots().first?.totalTokens == 155)
}
