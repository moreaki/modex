import Foundation
import ModexCore
import Testing

private let cliConversation = UUID(uuidString: "12345678-1234-1234-1234-1234567890AB")!

@Test func antigravityStatusCapturesOnlyProviderMetrics() throws {
    let directory = try providerTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let monitor = AntigravityMonitor(directory: directory)
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    let payload = """
    {"product":"antigravity","conversation_id":"\(cliConversation.uuidString)","conversation_title":"Test session",
     "workspace":{"project_dir":"/path/to/repo"},"email":"private@example.test","prompt":"private prompt",
     "model":{"display_name":"Gemini Test","effort":"high"},"plan_tier":"Pro","agent_state":"working",
     "context_window":{"total_input_tokens":110,"total_output_tokens":12,"context_window_size":2000,"used_percentage":5,
       "current_usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":60}},
     "quota":{"weekly":{"remaining_fraction":0.5,"reset_in_seconds":3600},"invalid":{"remaining_fraction":1.5}}}
    """
    let data = Data(payload.utf8)
    try monitor.captureStatus(data, at: now)
    try monitor.captureStatus(data, at: now.addingTimeInterval(2))
    let observation = try #require(monitor.observations(for: .cli).only)
    #expect(observation.id == cliConversation)
    #expect(observation.workspace == "repo")
    #expect(observation.model == "Gemini Test")
    #expect(observation.contextUsedPercent == 5)
    #expect(observation.inputTokens == 110)
    #expect(observation.lastCacheReadTokens == 60)
    #expect(observation.lastCacheWriteTokens == nil)
    #expect(observation.quotas.last?.remainingFraction == 0.5)
    #expect(observation.quotas.last?.resetAt == now.addingTimeInterval(3602))
    #expect(observation.quotas.count == 1)
    #expect(observation.isStale(at: now.addingTimeInterval(125)))
    let saved = try String(contentsOf: directory.appending(path: "cli/snapshot-v1.json"), encoding: .utf8)
    #expect(!saved.contains("private"))
    #expect(!saved.contains("/path/to"))
    #expect(throws: AntigravityMonitor.InputError.tooLarge) {
        try monitor.captureStatus(Data(repeating: 0, count: AntigravityMonitor.maximumInputBytes + 1))
    }
}

@Test func desktopActivityUsesFileMetadataAndAcceptsOnlyDesktopHooks() throws {
    let directory = try providerTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let brain = directory.appending(path: "desktop/brain")
    let transcript = brain.appending(path: "\(cliConversation.uuidString)/.system_generated/logs/transcript.jsonl")
    try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("private transcript, deliberately invalid JSON".utf8).write(to: transcript)
    let now = Date(timeIntervalSince1970: 2_000_000_000)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: transcript.path)
    let monitor = AntigravityMonitor(directory: directory.appending(path: "store"), desktopBrain: brain)
    let recent = try #require(monitor.observations(for: .desktop).only)
    #expect(recent.observedAt == now)
    #expect(recent.inputTokens == nil)
    let hook: (String, URL) throws -> Data = { event, uri in
        try JSONSerialization.data(withJSONObject: [
            "conversationId": cliConversation.uuidString, "hookEventName": event,
            "transcriptPath": uri.path, "fullyIdle": true, "modelName": "Gemini Test", "lastUserInput": "omit this",
        ])
    }
    try monitor.captureDesktopHook(hook("Stop", URL(filePath: "/var/tmp/cli-transcript.jsonl")), at: now)
    #expect(try monitor.observations(for: .desktop).only?.state == nil)
    try monitor.captureDesktopHook(hook("Stop", transcript), at: now.addingTimeInterval(1))
    #expect(try monitor.observations(for: .desktop).only?.state == "idle")
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(50)], ofItemAtPath: transcript.path)
    let updated = try #require(monitor.observations(for: .desktop).only)
    #expect(updated.observedAt == now.addingTimeInterval(50))
    #expect(updated.model == "Gemini Test")
    #expect(updated.state == nil)
    #expect(updated.quotas.isEmpty)
    #expect(try monitor.observations(for: .cli).isEmpty)
}

@Test(.timeLimit(.minutes(1))) func antigravityObservationWatchReceivesSnapshotReplacement() async throws {
    let directory = try providerTestDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let monitor = AntigravityMonitor(directory: directory)
    let updates = try monitor.updates(for: .cli)
    var events = updates.makeAsyncIterator()
    #expect(await events.next() != nil)
    let payload = Data(#"{"product":"antigravity","conversation_id":"12345678-1234-1234-1234-1234567890AB","agent_state":"idle"}"#.utf8)
    try monitor.captureStatus(payload)
    #expect(await events.next() != nil)
    #expect(try monitor.observations(for: .cli).only?.state == "idle")
}

private func providerTestDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "modex-provider-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
