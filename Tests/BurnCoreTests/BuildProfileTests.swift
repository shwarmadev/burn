import BurnCore
import BurnProfile
import CryptoKit
import Foundation
import Testing

/// The checked-in Swift values are the public profile's, scripts/profile-swift.sh writes a
/// profile's values (and nothing it cannot quote) for the scripted builds, and
/// scripts/check-burn-profile.sh refuses a binary built from another profile.
@Suite("build profile")
struct BuildProfileTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func publicProfile() throws -> [String: Any] {
        let data = try Data(contentsOf: root.appending(path: "profile/public.json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func sha256(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    /// Runs a script in scripts/ with `arguments` and returns its exit code.
    private static func run(_ script: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [root.appending(path: "scripts/\(script)").path] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Runs profile-swift.sh on `profile` into a temp file: its exit code and what it wrote.
    private static func generate(_ profile: URL) throws -> (status: Int32, swift: String?) {
        let out = FileManager.default.temporaryDirectory.appending(path: "Generated-\(UUID().uuidString).swift")
        defer { try? FileManager.default.removeItem(at: out) }
        let status = try run("profile-swift.sh", [profile.path, out.path])
        return (status, try? String(contentsOf: out, encoding: .utf8))
    }

    @Test("plain builds compile the public profile's values")
    func publicValues() throws {
        let profile = try Self.publicProfile()
        #expect(BuildProfile.loggerSubsystem == profile["loggerSubsystem"] as? String)
        #expect(BuildProfile.remoteHost == profile["remoteHost"] as? String)
        // A plain build carries no profile's markers, so no install accepts it.
        #expect(BuildProfile.profileDigest == "burn-profile-swift-sha256:none")
        #expect(builtProfiles.first == BuildProfile.profileDigest)
        #expect(builtProfiles.count == 2)
    }

    @Test("the generator writes the profile's values behind the build flag")
    func generatesValues() throws {
        let (status, swift) = try Self.generate(Self.root.appending(path: "profile/public.json"))
        let profile = try Self.publicProfile()
        #expect(status == 0)
        let text = try #require(swift)
        #expect(text.contains("#if BURN_PROFILE_GENERATED\n"))
        let logger = try #require(profile["loggerSubsystem"] as? String)
        let host = try #require(profile["remoteHost"] as? String)
        let digest = try Self.sha256(Self.root.appending(path: "profile/public.json"))
        // One literal, marker first, so a binary that reads any value carries the marker.
        #expect(text.contains("static let record = \"burn-profile-swift-sha256:\(digest)\\n\(logger)\\n\(host)\"\n"))
    }

    @Test("an install accepts only a binary carrying both markers of its profile", arguments: [
        (["engine", "swift"], true), (["engine"], false), (["swift"], false), ([], false),
    ])
    func checksBinaryProfile(parts: [String], accepted: Bool) throws {
        let profile = Self.root.appending(path: "profile/public.json")
        let digest = try Self.sha256(profile)
        let binary = FileManager.default.temporaryDirectory.appending(path: "burn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: binary) }
        // Markers between binary bytes, as a linker lays out C strings.
        var data = Data([0xCF, 0xFA, 0xED, 0xFE, 0])
        for part in parts { data += Data("burn-profile-\(part)-sha256:\(digest)".utf8) + Data([0]) }
        // Another profile's markers never count.
        data += Data("burn-profile-engine-sha256:\(String(repeating: "0", count: 64))".utf8) + Data([0])
        try data.write(to: binary)
        #expect(try Self.run("check-burn-profile.sh", [binary.path, profile.path]) == (accepted ? 0 : 1))
        // The app's binaries keep only the Swift marker, so build-app.sh checks that part alone.
        #expect(try Self.run("check-burn-profile.sh", [binary.path, profile.path, "swift"]) == (parts.contains("swift") ? 0 : 1))
        #expect(try Self.run("check-burn-profile.sh", [binary.path, profile.path, "web"]) == 2)
    }

    @Test("the generator refuses a value it cannot write as a plain name", arguments: [
        // "box\n": a trailing newline is refused, not trimmed (the plutil `printf x` guard).
        #"evil"; let x = ""#, "", "-flag", "has space", "back\\slash", "box\n",
    ])
    func refusesUnsafeValue(_ host: String) throws {
        var profile = try Self.publicProfile()
        profile["remoteHost"] = host
        let url = FileManager.default.temporaryDirectory.appending(path: "profile-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try JSONSerialization.data(withJSONObject: profile).write(to: url)
        let (status, swift) = try Self.generate(url)
        #expect(status != 0)
        #expect(swift == nil)
    }
}
