import AppKit
import LaunchGridCore

/// How the sandboxed build hands a user script to macOS (`NSUserUnixTask`,
/// `NSUserAppleScriptTask`), which runs it in a system service LaunchGrid can't signal.
struct UserScriptTasks: Sendable {
    /// Starts a Unix script writing to `output` and `error`; `done` gets its failure.
    var unix: @Sendable (_ url: URL, _ arguments: [String], _ output: FileHandle, _ error: FileHandle,
                         _ done: @escaping @Sendable (Error?) -> Void) throws -> Void
    /// Starts an AppleScript's `on run argv`; `done` gets what it returned and its error message.
    var appleScript: @Sendable (_ url: URL, _ arguments: [String],
                                _ done: @escaping @Sendable (_ result: String?, _ error: String?) -> Void) throws -> Void

    static let live = UserScriptTasks(
        unix: { url, arguments, output, error, done in
            let task = try NSUserUnixTask(url: url)
            task.standardOutput = output
            task.standardError = error
            task.execute(withArguments: arguments) { done($0) }
        },
        appleScript: { url, arguments, done in
            let task = try NSUserAppleScriptTask(url: url)
            task.execute(withAppleEvent: runEvent(arguments)) { result, error in
                done(result?.stringValue, error.map(ActionRunner.scriptError))
            }
        })

    /// The Apple event that calls an AppleScript's `on run argv` with `arguments`.
    nonisolated static func runEvent(_ arguments: [String]) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        let list = NSAppleEventDescriptor.list()
        for (i, a) in arguments.enumerated() { list.insert(NSAppleEventDescriptor(string: a), at: i + 1) }
        event.setParam(list, forKeyword: AEKeyword(keyDirectObject))
        return event
    }
}

/// An action's runs in the background: usually one, more when another copy was asked for.
struct RunHandle {
    var runs: [CodeRun] = []

    var canStop: Bool { runs.contains(where: \.canStop) }
    var startedAt: Date? { runs.map(\.startedAt).min() }

    func stop() { for run in runs { run.stop() } }
}
