import Foundation
import Testing
@testable import UsageWatchCore

@Suite("Claude limit hook installation")
struct ClaudeHookInstallationTests {
    @Test("recognises the documented hook when its binary is runnable")
    func recognisesTheDocumentedHook() throws {
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }

        #expect(ClaudeHookInstallation.status(settings: fixture.documentedSettings()) == .installed)
    }

    @Test("reports a hook whose binary is gone")
    func reportsAHookWhoseBinaryIsGone() throws {
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }
        try FileManager.default.removeItem(at: fixture.binary)

        // A stale bundle path exits 1 on every limit, which is worse than no hook at all.
        #expect(ClaudeHookInstallation.status(settings: fixture.documentedSettings()) == .missing)
    }

    @Test("reports a hook whose binary is not executable")
    func reportsAHookWhoseBinaryIsNotExecutable() throws {
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o644],
            ofItemAtPath: fixture.binary.path
        )

        #expect(ClaudeHookInstallation.status(settings: fixture.documentedSettings()) == .missing)
    }

    @Test("rejects an unquoted command path")
    func rejectsAnUnquotedCommandPath() throws {
        let fixture = try HookBinaryFixture(directoryName: "no-spaces")
        defer { fixture.remove() }

        #expect(ClaudeHookInstallation.status(settings: fixture.settings(command: "'\(fixture.binary.path)' note-limit")) == .installed)
        #expect(ClaudeHookInstallation.status(settings: fixture.settings(command: "\(fixture.binary.path) note-limit")) == .missing)
    }

    @Test("reports a missing hook")
    func reportsAMissingHook() throws {
        #expect(ClaudeHookInstallation.status(settings: Data("{}".utf8), isExecutable: { _ in true }) == .missing)
        #expect(ClaudeHookInstallation.status(settings: nil, isExecutable: { _ in true }) == .missing)
        // The documented command under the wrong hook key never fires on a rate limit.
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }
        #expect(ClaudeHookInstallation.status(settings: fixture.settings(command: fixture.documentedCommand, key: "Stop")) == .missing)
    }

    @Test("reports a hook pointing somewhere else")
    func reportsAHookPointingSomewhereElse() {
        #expect(ClaudeHookInstallation.status(
            settings: Data(
                #"{"hooks":{"StopFailure":[{"matcher":"rate_limit","hooks":[{"type":"command","command":"/usr/bin/true"}]}]}}"#.utf8
            ),
            isExecutable: { _ in true }
        ) == .missing)
    }

    @Test("reports a matcher that would not fire on a rate limit")
    func reportsAWrongMatcher() throws {
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }
        for matcher in ["*", "overloaded"] {
            #expect(ClaudeHookInstallation.status(settings: fixture.settings(command: fixture.documentedCommand, matcher: matcher)) == .missing)
        }
    }

    @Test("a home with the hook reads as installed")
    func hookOnAFixtureHomeIsInstalled() throws {
        // The call burn-control makes for status.json `claudeHook`: the settings file under
        // the home. Built in a temp home.
        let home = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: home) }
        let fixture = try HookBinaryFixture(in: home)
        let settings = home.appending(path: ".claude/settings.json")
        try FileManager.default.createDirectory(
            at: settings.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fixture.documentedSettings().write(to: settings)

        #expect(ClaudeHookInstallation.status(settings: try? Data(contentsOf: settings)) == .installed)
    }

    @Test("default markers accept the public burn-claude helper")
    func defaultMarkersAcceptBurnClaude() throws {
        let fixture = try HookBinaryFixture(directoryName: "Burn.app", binaryName: "burn-claude")
        defer { fixture.remove() }

        #expect(ClaudeHookInstallation.defaultCommandMarkers.contains("burn-claude"))
        #expect(ClaudeHookInstallation.status(settings: fixture.documentedSettings()) == .installed)
    }

    @Test("burn-claude must be the binary's file name, not just somewhere in its path")
    func burnClaudeMatchesTheFileNameOnly() throws {
        let fixture = try HookBinaryFixture(directoryName: "burn-claude-tools", binaryName: "true")
        defer { fixture.remove() }

        #expect(ClaudeHookInstallation.status(settings: fixture.documentedSettings()) == .missing)
    }

    @Test("burn-claude must be a file, in exactly the documented hook form")
    func burnClaudeNeedsAFileAndTheHookArgument() throws {
        let fixture = try HookBinaryFixture(directoryName: "Burn.app", binaryName: "burn-claude")
        defer { fixture.remove() }
        let path = fixture.binary.path
        let status = { ClaudeHookInstallation.status(settings: fixture.settings(command: $0)) }

        #expect(status("'\(path)' note-limit") == .installed)
        #expect(status("\(path) note-limit") == .missing)
        #expect(status(" '\(path)' note-limit") == .missing)
        #expect(status("'\(path)' note-limit\u{00A0}") == .missing)
        // A combining mark on the closing quote hides it from a Character search; bash still
        // sees the apostrophe byte. And a bare name would be a PATH search, not this file.
        #expect(status("'\(path)'\u{0301} note-limit") == .missing)
        #expect(status("'\(path)'\u{0301}x' note-limit") == .missing)
        #expect(status("'burn-claude' note-limit") == .missing)
        // Only a clean path to a regular file: no `..` tricks, no FIFO, no NUL.
        #expect(status("'\(path)/../burn-claude' note-limit") == .missing)
        #expect(status("'\(fixture.directory.path)/./burn-claude' note-limit") == .missing)
        #expect(status("'\(fixture.directory.path)//burn-claude' note-limit") == .missing)
        let fifo = fixture.directory.appending(path: "fifo/burn-claude")
        try FileManager.default.createDirectory(at: fifo.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(mkfifo(fifo.path, 0o755) == 0)
        #expect(status("'\(fifo.path)' note-limit") == .missing)
        // A combining mark right after a slash joins the two into one Character, which would
        // hide the `.` part from a Character-level split. The target is real (the clean path
        // reads installed), so only the byte-level split keeps the dotted path out.
        let marked = fixture.directory.appending(path: "\u{0301}x", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: marked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fixture.directory.appending(path: "x"), withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(
            atPath: marked.path + "/burn-claude",
            contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755]
        ))
        #expect(status("'\(fixture.directory.path)/\u{0301}x/burn-claude' note-limit") == .installed)
        #expect(status("'\(fixture.directory.path)/./\u{0301}x/burn-claude' note-limit") == .missing)
        #expect(status("'\(fixture.directory.path)/x/../\u{0301}x/burn-claude' note-limit") == .missing)
        #expect(ClaudeHookInstallation.status(
            settings: fixture.settings(command: "'\(path)\u{0}' note-limit"),
            commandMarkers: ["burn-claude\u{0}"]
        ) == .missing)
        #expect(status("'\(path)'") == .missing)
        #expect(status("'\(path)'note-limit") == .missing)
        #expect(status("'\(path)'\nnote-limit") == .missing)
        #expect(status("'\(path)' note-limit --quiet") == .missing)
        #expect(status("'\(path)' 'note-limit'") == .missing)
        #expect(status("'\(path)' note-limit-backup") == .missing)
        #expect(status("'\(path)' other note-limit") == .missing)

        // `note-limit` only in the path does not count.
        let inPath = try HookBinaryFixture(directoryName: "note-limit", binaryName: "burn-claude")
        defer { inPath.remove() }
        #expect(ClaudeHookInstallation.status(settings: inPath.settings(command: "'\(inPath.binary.path)'")) == .missing)

        // A directory named burn-claude is not the helper.
        let directory = fixture.directory.appending(path: "dir/burn-claude", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(status("'\(directory.path)' note-limit") == .missing)
    }

    @Test("burn-claude counts only as the plain documented entry, with hooks enabled")
    func burnClaudeNeedsThePlainEntry() throws {
        let fixture = try HookBinaryFixture(directoryName: "Burn.app", binaryName: "burn-claude")
        defer { fixture.remove() }
        let command = "'\(fixture.binary.path)' note-limit"
        func settings(hook extra: [String: Any] = [:], top: [String: Any] = [:]) -> Data {
            var hook: [String: Any] = ["type": "command", "command": command, "timeout": 5]
            hook.merge(extra) { $1 }
            var object: [String: Any] = ["hooks": ["StopFailure": [["matcher": "rate_limit", "hooks": [hook]]]]]
            object.merge(top) { $1 }
            return try! JSONSerialization.data(withJSONObject: object)
        }
        #expect(ClaudeHookInstallation.status(settings: settings()) == .installed)
        #expect(ClaudeHookInstallation.status(settings: settings(hook: ["args": ["note-limit"]])) == .missing)
        #expect(ClaudeHookInstallation.status(settings: settings(hook: ["if": "x"])) == .missing)
        #expect(ClaudeHookInstallation.status(settings: settings(hook: ["type": "http"])) == .missing)
        #expect(ClaudeHookInstallation.status(settings: settings(top: ["disableAllHooks": true])) == .missing)
        #expect(ClaudeHookInstallation.status(settings: settings(top: ["disableAllHooks": false])) == .installed)
    }

    @Test("another helper name never reads as installed, in any shape")
    func anotherHelperNameIsMissing() throws {
        // A stand-in for an older helper: a real runnable file, so only its name keeps it out.
        let old = try HookBinaryFixture(directoryName: "Old Helper.app", binaryName: "old-claude-helper")
        defer { old.remove() }
        #expect(ClaudeHookInstallation.status(settings: old.documentedSettings()) == .missing)
        #expect(ClaudeHookInstallation.status(settings: old.settings(command: "\(old.binary.path) note-limit")) == .missing)
        // Nor a binary under a folder with the name: the name must be the file itself.
        let nested = try HookBinaryFixture(directoryName: "old-claude-helper", binaryName: "true")
        defer { nested.remove() }
        #expect(ClaudeHookInstallation.status(settings: nested.documentedSettings(), commandMarkers: ["old-claude-helper"]) == .missing)
    }

    @Test("an explicit marker list is the only set of helper names accepted")
    func explicitMarkerListIsHonoured() throws {
        let other = try HookBinaryFixture(directoryName: "Old Helper.app", binaryName: "old-claude-helper")
        defer { other.remove() }
        let current = try HookBinaryFixture()
        defer { current.remove() }

        #expect(ClaudeHookInstallation.status(
            settings: other.documentedSettings(),
            commandMarkers: ["burn-claude"]
        ) == .missing)
        #expect(ClaudeHookInstallation.status(
            settings: other.documentedSettings(),
            commandMarkers: ["old-claude-helper"]
        ) == .installed)
        #expect(ClaudeHookInstallation.status(
            settings: current.documentedSettings(),
            commandMarkers: ["burn-claude"]
        ) == .installed)
        #expect(ClaudeHookInstallation.status(
            settings: current.documentedSettings(),
            commandMarkers: []
        ) == .missing)
    }

    @Test("treats settings it cannot read as unknown")
    func treatsUnreadableSettingsAsUnknown() {
        #expect(ClaudeHookInstallation.status(
            settings: Data("{ not json".utf8),
            isExecutable: { _ in true }
        ) == .unknown)
    }

    @Test("never writes the settings file")
    func neverWritesTheFile() throws {
        let fixture = try HookBinaryFixture()
        defer { fixture.remove() }
        let path = fixture.directory.appending(path: "settings.json")
        let contents = fixture.documentedSettings()
        try contents.write(to: path)
        let before = try FileManager.default.attributesOfItem(atPath: path.path)

        #expect(ClaudeHookInstallation.status(settings: try Data(contentsOf: path)) == .installed)

        let after = try FileManager.default.attributesOfItem(atPath: path.path)
        #expect(before[.modificationDate] as? Date == after[.modificationDate] as? Date)
        #expect(try Data(contentsOf: path) == contents)
    }
}

/// A real, runnable stand-in for the bundled CLI, so the status check can be exercised
/// against the filesystem without going anywhere near a real app bundle.
private final class HookBinaryFixture {
    let directory: URL
    let binary: URL

    /// The defaults are a stand-in bundle with a space in its name, as real app bundles have,
    /// and the public helper name.
    init(
        in parent: URL = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory),
        directoryName: String = "Some Helper.app",
        binaryName: String = "burn-claude"
    ) throws {
        directory = parent.appending(path: directoryName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        binary = directory.appending(path: binaryName)
        FileManager.default.createFile(
            atPath: binary.path,
            contents: Data("#!/bin/sh\n".utf8),
            attributes: [.posixPermissions: 0o755]
        )
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    /// The README form: the path is single-quoted because the bundle name has a space.
    var documentedCommand: String { "'\(binary.path)' note-limit" }

    func documentedSettings() -> Data {
        settings(command: documentedCommand)
    }

    func settings(command: String, key: String = "StopFailure", matcher: String = "rate_limit") -> Data {
        let object: [String: Any] = [
            "hooks": [
                key: [
                    [
                        "matcher": matcher,
                        "hooks": [["type": "command", "command": command, "timeout": 5]],
                    ]
                ]
            ]
        ]
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}
