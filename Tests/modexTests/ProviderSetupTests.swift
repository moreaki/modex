import Foundation
import Testing
@testable import modex

@Test func antigravitySetupAcceptsOnlyTheExpectedCheckedRelease() throws {
    let digest = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a"
        + "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f"
    let trusted = URL(string: "https://storage.googleapis.com/antigravity-public/antigravity-cli/release/cli.tar.gz")!
    let release = ModexProviderSetup.AntigravityRelease(url: trusted, sha512: digest)
    #expect(release.isSupported)
    for url in ["http://storage.googleapis.com/antigravity-public/antigravity-cli/cli.tar.gz",
                "https://storage.googleapis.com/another-bucket/cli.tar.gz",
                "https://storage.googleapis.com.example.org/antigravity-public/antigravity-cli/cli.tar.gz",
                "https://storage.googleapis.com/antigravity-public/antigravity-cli/install.sh"] {
        #expect(!ModexProviderSetup.AntigravityRelease(url: URL(string: url)!, sha512: digest).isSupported)
    }
    #expect(!ModexProviderSetup.AntigravityRelease(url: trusted, sha512: "incomplete").isSupported)

    let fixture = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: fixture) }
    try Data("abc".utf8).write(to: fixture)
    try ModexProviderSetup.verifyArchive(fixture, release: release)
    try Data("modified".utf8).write(to: fixture)
    #expect(throws: ModexProviderSetup.Failure.self) {
        try ModexProviderSetup.verifyArchive(fixture, release: release)
    }
}

@Test func signInLauncherPreservesPathsAndUsesOnlyProviderAuthArguments() throws {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appending(path: "modex sign-in 'fixture' \(UUID())")
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: folder) }
    let executable = folder.appending(path: "fake 'provider' $(false)")
    try Data("#!/bin/sh\nprintf '%s\\n' \"$#\" \"$@\"\n".utf8).write(to: executable)
    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    for (provider, expected) in [(ModexProviderSetup.antigravity, "0\n"), (.claude, "2\nauth\nlogin\n")] {
        let launcher = folder.appending(path: "\(provider.rawValue).command")
        try Data(provider.signInScript(executable: executable, directory: folder).utf8).write(to: launcher)
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = [launcher.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) == expected)
        #expect(!files.fileExists(atPath: launcher.path))
    }
}
