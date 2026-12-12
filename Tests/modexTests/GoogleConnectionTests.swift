import Foundation
import Testing
@testable import ModexCore
@testable import modex

private actor FakeGoogleConnection {
    let executable = URL(filePath: "/fixture/agy")
    var available = true
    var authenticated = false
    var calls = 0
    let quota: AntigravityAccountQuota

    init() throws {
        quota = try AntigravityQuotaService.decode(Data(#"""
            {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini","buckets":[
              {"id":"weekly","window":"weekly","remaining_fraction":0.5}]}]}}}
            """#.utf8), observedAt: Date(timeIntervalSince1970: 123))
    }

    nonisolated var connection: ModexDashboardProviderState.GoogleConnection {
        .init(discover: { await self.discover() }, fetch: { try await self.fetch($0) })
    }

    func discover() -> URL? { available ? executable : nil }
    func setAuthenticated(_ value: Bool) { authenticated = value }
    func removeExecutable() { available = false }

    func fetch(_ executable: URL) throws -> AntigravityAccountQuota {
        #expect(executable == self.executable)
        calls += 1
        guard authenticated else { throw AntigravityQuotaService.QuotaError.commandFailed(1) }
        return quota
    }
}

@MainActor
@Test func googleAutomaticallyVerifiesOnLaunchAndRefreshesOnReload() async throws {
    let fake = try FakeGoogleConnection()
    await fake.setAuthenticated(true)
    let state = ModexDashboardProviderState(googleConnection: fake.connection)
    let launch = try #require(state.refreshGoogleConnection(now: 10))
    #expect(state.checkingGoogle)
    let duplicate = try #require(state.refreshGoogleConnection(.reload, now: 11))
    await launch.value
    await duplicate.value
    #expect(await fake.calls == 1)
    #expect(state.googleQuotaVerified)
    #expect(state.googleQuota?.buckets.count == 1)
    #expect(state.refreshGoogleConnection(now: 12) == nil)

    await fake.setAuthenticated(false)
    await state.refreshGoogleConnection(.reload, now: 13)?.value
    #expect(await fake.calls == 2)
    #expect(state.googleQuota != nil)
    #expect(state.googleQuotaErrorKey != nil)
    #expect(!state.googleQuotaVerified)

    await fake.removeExecutable()
    await state.refreshGoogleConnection(.reload, now: 14)?.value
    #expect(state.googleExecutable == nil)
    #expect(state.googleQuota == nil)
    #expect(state.googleQuotaErrorKey == nil)
    #expect(await fake.calls == 2)
}

@MainActor
@Test func googleSignInRetriesBeforeTerminalExitAndStopsAfterVerification() async throws {
    let fake = try FakeGoogleConnection()
    let state = ModexDashboardProviderState(googleConnection: fake.connection)
    await state.refreshGoogleConnection(now: 10)?.value
    #expect(!state.googleQuotaVerified)
    #expect(state.refreshGoogleConnection(.signIn, now: 11) == nil)

    await fake.setAuthenticated(true)
    let attempt = try #require(state.refreshGoogleConnection(.signIn, now: 16))
    await attempt.value
    #expect(state.googleQuotaVerified)
    #expect(state.googleQuotaErrorKey == nil)
    #expect(state.refreshGoogleConnection(.signIn, now: 80) == nil)
    #expect(await fake.calls == 2)
}
