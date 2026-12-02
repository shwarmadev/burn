// The `burn-control` command itself, kept in the library so any entry point (the public
// binary, or a private one) can run it with its own ControlExtension. main.swift only picks
// the extension and calls `ControlCommand.run`.
import Foundation
import UsageWatchCore
import UsageWatchModels

public enum ControlCommand {
    /// What a command line asks for. Kept apart from running it so the parsing is tested.
    enum Invocation: Equatable {
        case run(automaticResets: Bool)
        case status(json: Bool)
        case authorize
        case send(ControlRequest)
    }

    /// Nil means bad usage: print the usage text and exit 2.
    static func invocation(from arguments: [String]) -> Invocation? {
        switch arguments.first {
        case "run":
            let flags = Set(arguments.dropFirst())
            guard flags.isSubset(of: ["--automatic-resets"]) else { return nil }
            return .run(automaticResets: flags.contains("--automatic-resets"))
        case "status":
            let flags = Set(arguments.dropFirst())
            guard flags.isSubset(of: ["--json"]) else { return nil }
            return .status(json: flags.contains("--json"))
        case "authorize":
            return .authorize
        default:
            guard let request = try? ControlCommandLine.request(from: arguments) else { return nil }
            return .send(request)
        }
    }

    /// Runs `burn-control` with `arguments` (without the program name) and returns its exit
    /// code; some failures exit the process directly. `composition` is the entry point's
    /// choice: its names word the status text, answers and notifications; its extension and
    /// hook markers are only used for `run`.
    @MainActor
    public static func run(arguments: [String], composition: ControlComposition) async -> Int32 {
        let names = composition.names
        let folder = ControlFolder(names: names)
        switch invocation(from: arguments) {
        case nil:
            fail(ControlCommandLine.usage())
        case .run(let automaticResets):
            let daemon = ControlDaemon(
                folder: folder,
                automaticResets: automaticResets,
                hookCommandMarkers: composition.hookCommandMarkers,
                controlExtension: composition.controlExtension
            )
            guard daemon.started else {
                // Exit so launchd tries again later; the usual cause is the original Control app still running.
                fail("burn-control could not start: \(daemon.failureMessage ?? "unknown error")")
            }
            await daemon.run()
            return 0
        case .status(let json):
            return printStatus(folder, json: json)
        case .authorize:
            return await ControlAuthorization.run()
        case .send(let request):
            // Before any request is written: the code has to be typed somewhere.
            if request.pasteCode == true, isatty(STDIN_FILENO) == 0 {
                fail("--paste-code needs a terminal to paste the code into.")
            }
            return await send(request, to: folder.queue)
        }
    }

    /// Exit codes: 1 the action failed, 2 bad usage or setup, 3 the service is not answering,
    /// 4 no answer in time (the action may still finish), 130 interrupted.
    static func fail(_ message: String, code: Int32 = 2) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(code)
    }

    /// 0 when the service ran the action, 1 when it answered with a failure.
    static func exitCode(for response: ControlResponse) -> Int32 {
        response.ok ? 0 : 1
    }

    /// Ctrl-C while a request still waits to be picked up takes it back, so it can never run
    /// later by surprise. Once picked up it runs to the end, as a clicked button did, except
    /// that a `--paste-code` sign-in is told to stop waiting for a code (`relay`), and a lost
    /// SSH session (SIGHUP) counts as an interrupt there.
    @MainActor private static var interruptSources: [DispatchSourceSignal] = []
    @MainActor private static func withdrawOnInterrupt(_ request: ControlRequest, from queue: ControlQueue, relay: ControlPasteRelay?) {
        for code in interruptSignals(pasteCode: relay != nil) {
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler {
                fail(interrupted(request, queue: queue, relay: relay), code: 130)
            }
            source.resume()
            interruptSources.append(source)
        }
    }

    static func interruptSignals(pasteCode: Bool) -> [Int32] {
        pasteCode ? [SIGINT, SIGTERM, SIGHUP] : [SIGINT, SIGTERM]
    }

    /// What an interrupt does before the command exits; returns the message to print.
    @MainActor static func interrupted(_ request: ControlRequest, queue: ControlQueue, relay: ControlPasteRelay?) -> String {
        let withdrawn = queue.withdraw(id: request.id)
        // A request taken back never started a sign-in: nothing to tell the service.
        if withdrawn { relay?.finish() } else { relay?.cancel() }
        return withdrawn
            ? "Cancelled; the request was not run."
            : "Interrupted, but the service already took the request. Check `burn-control status`."
    }

    /// Sends a request to the running service and prints its answer.
    @MainActor private static func send(_ request: ControlRequest, to queue: ControlQueue) async -> Int32 {
        let relay = request.pasteCode == true
            ? ControlSignInFiles(directory: queue.signIn, id: request.id).map {
                ControlPasteRelay(files: $0, prompt: TerminalCodePrompt()) { text in
                    FileHandle.standardOutput.write(Data(text.utf8))
                }
            }
            : nil
        withdrawOnInterrupt(request, from: queue, relay: relay)
        do {
            try queue.submit(request)
        } catch {
            fail("The request could not be written: \(error)")
        }
        let start = Date()
        var claimed = false
        while true {
            if let response = queue.takeResponse(id: request.id) {
                relay?.finish()
                print(response.message)
                return exitCode(for: response)
            }
            relay?.tick()
            // Input ended and the service was told to stop: its answer is due at once.
            if let gaveUpAt = relay?.gaveUpAt, Date().timeIntervalSince(gaveUpAt) > 15 {
                fail("The service has not answered. Check `burn-control status`.", code: 4)
            }
            let waited = Date().timeIntervalSince(start)
            // Unclaimed after half a minute: the service is down or stuck. Take the request back
            // so it can never run later by surprise.
            if !claimed, waited > 30 {
                if queue.withdraw(id: request.id) {
                    relay?.finish()
                    fail("burn-control is not running or not answering. See `burn-control status` and ~/Library/Logs/burn-control.log.", code: 3)
                }
                claimed = true
            }
            // The service may wait up to two minutes for a running refresh before starting.
            if waited > request.action.answerTimeout + 180 {
                relay?.cancel()
                fail("No answer yet. Check `burn-control status`; the action may still finish.", code: 4)
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    private static func printStatus(_ folder: ControlFolder, json: Bool) -> Int32 {
        let file = folder.status
        guard let data = try? Data(contentsOf: file) else { fail("No status yet. Is burn-control running?") }
        if json {
            FileHandle.standardOutput.write(data)
            print()
            return 0
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let status = try? decoder.decode(ControlStatus.self, from: data) else { fail("The status file could not be read.") }
        print(StatusText.render(status, now: Date(), names: folder.names))
        return 0
    }
}

/// An extension that adds nothing: no ops hooks, no extra actions, nothing in status.json.
/// For an entry point that runs only usage tracking and account switching.
public final class NoControlExtension: ControlExtension {
    public init() {}

    public var credentialChanges: (any CodexCredentialChangeRecording)? { nil }
    public var codexSwitchHeld: @Sendable () -> Bool { { false } }
    public func start(owner: AnyObject, usageOnly: @escaping @MainActor () -> Bool) {}
    public func didRefresh(_ snapshot: UsageWatchSnapshot) async {}
    public func usageOnlyChanged(_ change: UsageOnlyChange) async {}
    public nonisolated func cancelTasks() {}
    public func handle(_ action: ControlAction) async -> (ok: Bool, message: String)? { nil }
    public var canRecheckCodexSessions: Bool { false }
    public var status: ControlExtensionStatus {
        ControlExtensionStatus(restartStatus: nil, codexSessions: nil, isBusy: false)
    }
}
