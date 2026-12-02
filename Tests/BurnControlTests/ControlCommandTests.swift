// The pure parts of `burn-control` (what a command line asks for, how an answer maps to an
// exit code) and the inert NoControlExtension. Nothing here starts a service, sends a
// request or touches a real home.
import Foundation
import Testing
import UsageWatchCore
import UsageWatchModels
@testable import BurnControl

struct ControlCommandTests {
    typealias Invocation = ControlCommand.Invocation

    @Test func serviceCommands() {
        #expect(ControlCommand.invocation(from: ["run"]) == .run(automaticResets: false))
        #expect(ControlCommand.invocation(from: ["run", "--automatic-resets"]) == .run(automaticResets: true))
        #expect(ControlCommand.invocation(from: ["run", "--automatic-resets", "--automatic-resets"]) == .run(automaticResets: true))
        #expect(ControlCommand.invocation(from: ["status"]) == .status(json: false))
        #expect(ControlCommand.invocation(from: ["status", "--json"]) == .status(json: true))
        #expect(ControlCommand.invocation(from: ["authorize"]) == .authorize)
        // As before, authorize ignores anything after it.
        #expect(ControlCommand.invocation(from: ["authorize", "extra"]) == .authorize)
    }

    @Test func badUsage() {
        for arguments in [
            [], ["bogus"], ["help"], ["--help"],
            ["run", "--json"], ["run", "now"],
            ["status", "--automatic-resets"], ["status", "all"],
            ["switch", "claude"], ["switch", "gemini", "a@example.com"], ["switch", "claude", ""],
            ["reset", "claude", "a@example.com"], ["usage-only", "maybe"], ["refresh", "now"],
            // --paste-code only last, and only on a Claude reauth or add.
            ["switch", "claude", "a@example.com", "--paste-code"], ["reauth", "codex", "a@example.com", "--paste-code"],
            ["add", "codex", "--paste-code"], ["refresh", "--paste-code"], ["reauth", "claude", "--paste-code"],
            ["reauth", "claude", "--paste-code", "a@example.com"], ["add", "--paste-code", "claude"],
            ["reauth", "claude", "a@example.com", "--paste-code", "--paste-code"], ["--paste-code"],
        ] {
            #expect(ControlCommand.invocation(from: arguments) == nil, "\(arguments)")
        }
    }

    @Test func requestsGoToTheService() throws {
        let cases: [([String], ControlAction, String?, Bool?)] = [
            (["switch", "claude", "a@example.com"], .switchClaude, "a@example.com", nil),
            (["switch", "codex", "id-1"], .switchCodex, "id-1", nil),
            (["reauth", "claude", "a@example.com"], .reauthClaude, "a@example.com", nil),
            (["add", "codex"], .addCodex, nil, nil),
            (["reset", "codex", "id-1"], .resetCodex, "id-1", nil),
            (["usage-only", "on"], .usageOnly, nil, true),
            (["usage-only", "off"], .usageOnly, nil, false),
            (["prepare-claude"], .prepareClaude, nil, nil),
            (["recheck-codex-sessions"], .recheckCodexSessions, nil, nil),
            (["update-host"], .updateHost, nil, nil),
            (["refresh"], .refresh, nil, nil),
        ]
        for (arguments, action, account, enabled) in cases {
            guard case .send(let request) = ControlCommand.invocation(from: arguments) else {
                Issue.record("\(arguments) is not a request")
                continue
            }
            #expect(request.action == action, "\(arguments)")
            #expect(request.account == account, "\(arguments)")
            #expect(request.enabled == enabled, "\(arguments)")
            #expect(request.pasteCode == nil, "\(arguments)")
        }
    }

    @Test func pasteCodeAsksForTheCodeOverTheCommand() throws {
        for (arguments, action, account) in [
            (["reauth", "claude", "a@example.com", "--paste-code"], ControlAction.reauthClaude, "a@example.com" as String?),
            (["add", "claude", "--paste-code"], .addClaude, nil),
        ] {
            guard case .send(let request) = ControlCommand.invocation(from: arguments) else {
                Issue.record("\(arguments) is not a request")
                continue
            }
            #expect(request.action == action)
            #expect(request.account == account)
            #expect(request.pasteCode == true)
            #expect(ControlSignInFiles(directory: URL(filePath: "/x"), id: request.id) != nil, "the id names the sign-in files")
        }
    }

    @Test func answersMapToExitCodes() {
        #expect(ControlCommand.exitCode(for: ControlResponse(id: "a", ok: true, message: "done")) == 0)
        #expect(ControlCommand.exitCode(for: ControlResponse(id: "a", ok: false, message: "no")) == 1)
    }

    @MainActor
    @Test func noControlExtensionIsInert() async {
        let none = NoControlExtension()
        #expect(none.credentialChanges == nil)
        #expect(none.codexSwitchHeld() == false)
        #expect(none.status == ControlExtensionStatus(restartStatus: nil, codexSessions: nil, isBusy: false))
        for action in ControlAction.allCases {
            #expect(await none.handle(action) == nil, "\(action)")
        }
        // The hooks do nothing and must not crash or hold the owner.
        var owner: NSObject? = NSObject()
        weak var weakOwner = owner
        none.start(owner: owner!, usageOnly: { false })
        owner = nil
        #expect(weakOwner == nil)
        await none.usageOnlyChanged(.willEnable)
        none.cancelTasks()
    }
}
