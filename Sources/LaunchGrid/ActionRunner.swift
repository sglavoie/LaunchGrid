import AppKit
import LaunchGridCore

/// Runs actions: opens a link, a file (optionally with a chosen app) or an Apple Shortcut, and
/// runs shell commands (the downloadable build only) and scripts from the Application Scripts
/// folder (both builds), in the background or in a terminal.
///
/// Running happens in two parts. `plan` works out what to open from the action and the
/// argument typed after its keyword, and fails at once on a bad link, while the grid is still
/// up to say so. `perform` then hands it to the system.
@MainActor
final class ActionRunner {

    var system: System

    /// The Application Scripts folder user scripts are run from. Tests point it elsewhere.
    var scriptsDirectory: URL

    /// The terminal app commands in terminal mode open in; nil for Terminal.
    var terminalApp: @MainActor () -> URL? = { nil }

    /// How the sandboxed build hands a script to macOS. Tests swap in their own.
    var scriptTasks: UserScriptTasks = .live

    init(system: System = .live, scriptsDirectory: URL = ActionRunner.applicationScriptsDirectory) {
        self.system = system
        self.scriptsDirectory = scriptsDirectory
    }
}

extension ActionRunner {
    struct Failure: LocalizedError, Equatable {
        var message: String
        var errorDescription: String? { message }

        static var invalidLink: Failure { Failure(message: String(localized: "Not a valid link")) }
        /// The Mac App Store build runs in the App Sandbox, which can't run commands.
        static var commandsUnavailable: Failure {
            Failure(message: String(localized: "Commands run only in the version of LaunchGrid from its website. Use a script in the Application Scripts folder, or a Shortcut, instead."))
        }
        static var terminalUnavailable: Failure {
            Failure(message: String(localized: "This version of LaunchGrid can't open scripts in a terminal. Run it in the background instead."))
        }
        static var noCommand: Failure { Failure(message: String(localized: "No command is entered")) }
        // Where the shell would read what's typed after a keyword as code, or {query} can't be
        // swapped for a reference to it.
        static var placeholderInBackticks: Failure {
            Failure(message: String(localized: "{query} can't go inside backticks. Use $(…) instead."))
        }
        static var placeholderInParameter: Failure {
            Failure(message: String(localized: "{query} can't go inside ${…}. Use $LAUNCHGRID_QUERY there instead."))
        }
        static var placeholderInArithmetic: Failure {
            Failure(message: String(localized: "{query} can't go inside $((…)), ((…)), $[…] or a subscript like a[…], even in quotes or a $(…), where the shell would run what's typed as code. Use it as plain text outside them instead."))
        }
        static var placeholderInNumericTest: Failure {
            Failure(message: String(localized: "{query} can't go inside a [[ … ]] test that compares numbers (-eq, -lt and the like) or checks -v or -t, where the shell would run what's typed as code. Compare it as text with == instead."))
        }
        static var placeholderInBuiltin: Failure {
            Failure(message: String(localized: "{query} can't be an argument of let, integer, float, repeat, shift, exit, return, break, continue, logout, read, unset, vared, getopts, getln, sysread, zformat, zparseopts, zregexparse, zsystem or zselect, a variable name for typeset, declare, local, private or export (or after [ -v, test -v, set -A, strftime -s, zstat -A, syserror -e, sysopen -u, syswrite -c, pcre_match -v or pcre_match -a), an argument of zstyle with an option, or an argument of printf %d (and other number formats), print -v, print -P or printf -v, or the value of a variable that holds a number (typeset -i n and then n={query}, or zsh's own, like SECONDS), where zsh would run what's typed as code. Use it as plain text instead."))
        }
        static var placeholderAsOption: Failure {
            Failure(message: String(localized: "{query} can't go where print, printf, set, strftime, zstat, syserror, sysopen, zstyle, zformat, syswrite or pcre_match still read options, where what's typed could start one that names a variable (-v, -A) and zsh would run it as code. Put -- before it: print -r -- {query}."))
        }
        static var placeholderInArithmeticVariable: Failure {
            Failure(message: String(localized: "A variable that holds {query} (n={query}, read n, for n in {query}, or $1 and the like) can't be used in $((…)), ((…)), $[…], a subscript, let, a [[ … ]] test that compares numbers or printf %d, where zsh would run what's typed as code. Compare or print it as text instead."))
        }
        static var placeholderInCode: Failure {
            Failure(message: String(localized: "{query} can't be part of code another program runs (after -c, -e or -pe, in a sed or awk program, in sqlite3's SQL, with eval, trap, watch or ssh, in a function, alias or PS4 it's stored in, in a tmux or screen command, after vim -c or git -c, or in input piped to a shell, osascript or m4), where what's typed would run as code. Pass it as an argument of its own, or read $LAUNCHGRID_QUERY in that code instead."))
        }
        static var placeholderInGlobQualifier: Failure {
            Failure(message: String(localized: "{query} can't go inside parentheses that end a word, like the glob qualifier in *(e:'…':), where zsh would run what's typed as code. Use $LAUNCHGRID_QUERY there instead."))
        }
        static var placeholderAfterHereDocument: Failure {
            Failure(message: String(localized: "{query} can't go in or after a here-document (<<). Use $LAUNCHGRID_QUERY there instead."))
        }
        static var noScript: Failure { Failure(message: String(localized: "No script is chosen")) }
        static func scriptNotFound(_ name: String) -> Failure {
            Failure(message: String(localized: "Script not found: \(name)"))
        }
        static func folderNotFound(_ path: String) -> Failure {
            Failure(message: String(localized: "The working folder “\(FileManager.default.displayName(atPath: path))” could not be found."))
        }
        static var noShortcut: Failure { Failure(message: String(localized: "No Shortcut is chosen")) }
        static var noFile: Failure { Failure(message: String(localized: "No file is chosen")) }
        static func fileNotFound(_ path: String) -> Failure {
            Failure(message: String(localized: "“\(FileManager.default.displayName(atPath: path))” could not be found."))
        }
        static func noAccess(_ path: String) -> Failure {
            Failure(message: String(localized: "LaunchGrid has no access to “\(FileManager.default.displayName(atPath: path))”. Choose it again."))
        }
        static func appNotFound(_ path: String) -> Failure {
            Failure(message: String(localized: "The app chosen to open it, “\(FileManager.default.displayName(atPath: path))”, is no longer on this Mac."))
        }
    }

    /// What running an action opens.
    enum Plan: Equatable {
        /// A link, a deep link or a `shortcuts://` URL.
        case open(URL)
        case openFile(path: String, appPath: String?)
        /// A command or a script, run in the background or in a terminal.
        case code(CodeJob)
    }

    /// The system calls `perform` makes. Tests swap in their own.
    struct System {
        var open: @MainActor (URL, NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication?
        var openWith: @MainActor (URL, URL, NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication?
        /// The URL to open a path through: in the sandbox, its bookmark's, whose access is in use.
        var access: @MainActor (String) -> URL
        /// Whether LaunchGrid lacks sandbox access to a path, rather than the path being gone.
        var lacksAccess: @MainActor (String) -> Bool
        var exists: @Sendable (String) -> Bool

        static var live: System { System(
            open: { url, config in
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<SendableApp, Error>) in
                    NSWorkspace.shared.open(url, configuration: config) { app, error in Self.resume(c, app, error) }
                }.app
            },
            openWith: { url, app, config in
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<SendableApp, Error>) in
                    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: config) { app, error in Self.resume(c, app, error) }
                }.app
            },
            access: { FileAccess.url(for: $0) },
            lacksAccess: { Sandbox.isActive && !FileAccess.isGranted($0) },
            exists: { FileManager.default.fileExists(atPath: $0) }
        ) }

        /// Through the completion handler, whose app can be nil (a link handed to an app
        /// already running), which the async form of these calls doesn't allow for.
        private nonisolated static func resume(_ c: CheckedContinuation<SendableApp, Error>, _ app: NSRunningApplication?, _ error: Error?) {
            if let error { c.resume(throwing: error) } else { c.resume(returning: SendableApp(app: app)) }
        }
    }

    struct SendableApp: @unchecked Sendable { var app: NSRunningApplication? }

    /// Runs `action`, with `argument` in place of `{query}`.
    /// - Parameter activates: false leaves what opens behind the grid, which stays up.
    @discardableResult
    func run(_ action: Action, argument: String?, activates: Bool = true) async throws -> NSRunningApplication? {
        try await perform(Self.plan(action.kind, argument: argument), activates: activates)
    }

    /// Opens what `plan` names; returns the app that opened it, when the system says.
    @discardableResult
    /// - Parameter onStart: given a background run as it starts, so whoever asked can stop it
    ///   (LaunchGrid quitting while the editor's Test waits for it).
    func perform(_ plan: Plan, activates: Bool = true,
                 onStart: (@MainActor (CodeRun) -> Void)? = nil) async throws -> NSRunningApplication? {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        switch plan {
        case .open(let url):
            return try await system.open(url, config)
        case .code(let job):
            switch job.mode {
            case .terminal:
                try await openInTerminal(job)
            case .background:
                let result = await runToEnd(job, onStart: onStart)
                if !result.succeeded { throw RunFailure(result: result) }
            }
            return nil
        case .openFile(let path, let appPath):
            let url = system.access(path)
            let appURL = appPath.map(system.access)
            // Looked at off the main thread, so a stalled volume doesn't hang the app.
            let exists = system.exists
            let (fileThere, appThere) = await Disk.run { (exists(path), appPath.map(exists) ?? true) }
            if !fileThere { throw system.lacksAccess(path) ? Failure.noAccess(path) : Failure.fileNotFound(path) }
            if let appPath, !appThere { throw system.lacksAccess(appPath) ? Failure.noAccess(appPath) : Failure.appNotFound(appPath) }
            do {
                guard let appURL else { return try await system.open(url, config) }
                return try await system.openWith(url, appURL, config)
            } catch {
                // The sandbox can let LaunchGrid see a file it may not hand on, and the system
                // then only says the app "could not be launched": say what's missing instead.
                if system.lacksAccess(path), !Launcher.isUserCancel(error) { throw Failure.noAccess(path) }
                throw error
            }
        }
    }

    /// What running `kind` with `argument` opens. Throws for a template that isn't a link once
    /// the argument is in, and for the kinds that can't run yet.
    nonisolated static func plan(_ kind: ActionKind, argument: String?) throws -> Plan {
        switch kind {
        case .openURL(let template):
            let text = template.replacingOccurrences(of: ActionKind.argumentPlaceholder, with: encoded(argument ?? ""))
            return .open(try link(text))
        case .openFile(let path, let appPath):
            guard !path.isEmpty else { throw Failure.noFile }
            return .openFile(path: path, appPath: appPath.flatMap { $0.isEmpty ? nil : $0 })
        case .shortcut(let name, let input):
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { throw Failure.noShortcut }
            var text = "shortcuts://run-shortcut?name=\(encoded(name))"
            // The argument stands in for {query} in the input; with no input set, it is the input.
            let given = input.map { $0.replacingOccurrences(of: ActionKind.argumentPlaceholder, with: argument ?? "") } ?? argument
            if let given, !given.isEmpty { text += "&input=text&text=\(encoded(given))" }
            return .open(try link(text))
        case .shell(let command, let runMode, let workingDirectory, let timeoutSeconds):
            #if APP_STORE
            throw Failure.commandsUnavailable
            #else
            guard commandsAvailable else { throw Failure.commandsUnavailable }
            guard !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noCommand }
            return .code(CodeJob(program: .shell(try substitutingArgument(in: command)), argument: argument,
                                 workingDirectory: workingDirectory.flatMap { $0.isEmpty ? nil : $0 },
                                 timeout: CodeJob.timeout(timeoutSeconds), mode: runMode))
            #endif
        case .userScript(let fileName, let arguments, let runMode):
            guard !fileName.isEmpty else { throw Failure.noScript }
            if Sandbox.isActive && runMode == .terminal { throw Failure.terminalUnavailable }
            let given = arguments.map { $0.replacingOccurrences(of: ActionKind.argumentPlaceholder, with: argument ?? "") }
            return .code(CodeJob(program: .script(fileName: fileName, arguments: given), argument: argument,
                                 workingDirectory: nil, timeout: CodeJob.timeout(nil), mode: runMode))
        }
    }

    /// Whether shell commands can run: not in the Mac App Store build, nor in any sandboxed one.
    nonisolated static var commandsAvailable: Bool {
        #if APP_STORE
        false
        #else
        !Sandbox.isActive
        #endif
    }

    /// `command` with each `{query}` replaced by a reference to `$LAUNCHGRID_QUERY`, which both
    /// background and terminal runs set to the argument. The argument itself never becomes part
    /// of the command's text, so nothing in it (quotes, `;`, `$(…)`, newlines) is read as shell
    /// syntax: a parameter's value isn't parsed again. The reference fits where `{query}` is:
    /// unquoted, inside '…', "…" or $'…' it stays one piece of text, as typed; in a comment it is
    /// left alone. Throws for places where the shell would read the value as code or the
    /// reference can't fit: backticks, `${…}`, arithmetic (`$((…))`, `((…))`, `$[…]`, array
    /// subscripts), `[[ … ]]` tests that compare numbers, and here-documents. Each of these is
    /// refused however deeply the placeholder sits inside it, quoted or in a `$(…)`: zsh still
    /// evaluates a quoted value in arithmetic, and the output of a `$(…)` there too.
    nonisolated static func substitutingArgument(in command: String) throws -> String {
        // The shell drops a backslash-newline before reading tokens, except inside '…', $'…' and
        // comments, so `-e\⏎q` is `-eq` and `$(\⏎(` is `$((`. Join them the same way first, until
        // none is left where the shell would join it, so every check sees the shell's tokens.
        var joined = command
        while true {
            let (text, changed) = try scan(joined, joiningOnly: true)
            if !changed { break }
            joined = text
        }
        return try scan(joined, joiningOnly: false).text
    }
}
