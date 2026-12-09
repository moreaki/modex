import Foundation
import Testing
@testable import ModexCore
@testable import modex

// Structural fixture based on a recorded 1.5.22 `agy usage --json` response.
private let agyQuotaResponse = #"""
    {"conversation_id":"","status":"SUCCESS","response":"","command":{"name":"usage","data":{"groups":[
      {"name":"Gemini Models","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","window":"weekly",
        "remaining_fraction":0.43,"reset_time":"2026-12-10T06:54:52Z"}]},
      {"name":"Claude and GPT models","buckets":[{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h",
        "remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]},
      {"name":"Additional quota","buckets":[{"id":"new-quota","remaining_amount":0,"reset_time":"2026-12-10T06:54:52.102Z"},
        {"id":"invalid","remaining_fraction":1.04}, {"id":"disabled","disabled":true}]}
    ]}}}
    """#

@Test func antigravityQuotaUsesReportedGroupsAndOmissions() throws {
    let now = Date(timeIntervalSince1970: 123)
    let quota = try AntigravityQuotaService.decode(Data(agyQuotaResponse.utf8), observedAt: now)
    #expect(quota.observedAt == now)
    #expect(quota.buckets.map(\.id) == ["gemini-weekly", "3p-5h", "new-quota", "disabled"])
    #expect(quota.buckets.first?.modelGroup == "Gemini Models")
    #expect(quota.buckets.first?.limit == "Weekly Limit Remaining")
    #expect(quota.buckets.first?.window == "weekly")
    #expect(quota.buckets.first?.remainingFraction == 0.43)
    #expect(quota.buckets.first?.resetAt == ISO8601DateFormatter().date(from: "2026-12-10T06:54:52Z"))
    #expect(quota.buckets.dropFirst().first?.resetAt == nil)
    #expect(quota.buckets.first { $0.id == "new-quota" }?.remainingAmount == 0)
    #expect(quota.buckets.first { $0.id == "new-quota" }?.resetAt != nil)
    #expect(quota.buckets.last?.disabled == true)
    #expect(throws: AntigravityQuotaService.QuotaError.invalidResponse) {
        try AntigravityQuotaService.decode(Data(#"{"status":"SUCCESS","command":{"name":"models","data":{"groups":[]}}}"#.utf8), observedAt: now)
    }
}

@Test func antigravityQuotaSetupMessagesDistinguishInstallUpdateAndSignIn() throws {
    let cases: [(AntigravityQuotaService.QuotaError, String)] = [
        (.executableUnavailable, "providers.agyMissing"),
        (.unsupportedVersion, "providers.agyOld"),
        (.commandFailed(1), "providers.agyCheckFailed"),
        (.invalidResponse, "providers.agyCheckFailed"),
        (.timedOut, "providers.agyTimedOut"),
        (.launchFailed, "providers.agyReadFailed"),
    ]
    for (error, key) in cases {
        #expect(ModexProviderPresentation.antigravityQuotaErrorKey(error) == key)
    }
    let keys = Set(cases.map(\.1)).union(["providers.agyInstall", "providers.agySetup"])
    for language in ["de", "en", "es", "fr", "it"] {
        let bundle = try #require(ModexStrings.bundle(for: language))
        for key in keys {
            #expect(bundle.localizedString(forKey: key, value: nil, table: nil) != key)
        }
    }
}

@Test func antigravityQuotaExecutesOnlySupportedStandaloneRead() async throws {
    let directory = try makeAntigravityQuotaFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let executable = try makeAntigravityQuotaExecutable(in: directory, script: """
        if [ "$1" = --version ]; then printf '%s\n' 'agy version 1.5.22'; exit 0; fi
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 9
        if read -r ignored; then exit 10; fi
        printf '%s\n' '\(agyQuotaResponse)'
        """)
    let quota = try await AntigravityQuotaService(executableURL: executable).fetch()
    #expect(quota.buckets.count == 4)

    let older = try makeAntigravityQuotaExecutable(in: directory, name: "old-agy", script: """
        [ "$1" = --version ] || exit 9
        printf '%s\n' '1.5.21'
        """)
    await #expect(throws: AntigravityQuotaService.QuotaError.unsupportedVersion) {
        try await AntigravityQuotaService(executableURL: older).fetch()
    }
}

@Test func antigravityQuotaStopsTimedOutAndOversizedCommands() async throws {
    let directory = try makeAntigravityQuotaFixtureDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let timeout = try makeAntigravityQuotaExecutable(in: directory, script: """
        if [ "$1" = --version ]; then printf '%s\n' '1.5.22'; exit 0; fi
        exec /bin/sleep 5
        """)
    await #expect(throws: AntigravityQuotaService.QuotaError.timedOut) {
        try await AntigravityQuotaService(executableURL: timeout, timeoutSeconds: 0.1).fetch()
    }
    let overflow = try makeAntigravityQuotaExecutable(in: directory, name: "large-agy", script: """
        if [ "$1" = --version ]; then printf '%s\n' '1.5.22'; exit 0; fi
        exec /usr/bin/head -c 270000 /dev/zero
        """)
    await #expect(throws: AntigravityQuotaService.QuotaError.outputTooLarge) {
        try await AntigravityQuotaService(executableURL: overflow).fetch()
    }
}

private func makeAntigravityQuotaFixtureDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "modex-agy-\(UUID())", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}

private func makeAntigravityQuotaExecutable(in directory: URL, name: String = "agy", script: String) throws -> URL {
    let executable = directory.appending(path: name)
    try Data("#!/bin/sh\n\(script)\n".utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    return executable
}
