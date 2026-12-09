import AppKit
import LaunchGridCore

extension ActionRunner {
    /// `~/Library/Application Scripts/com.sglavoie.launchgrid`, where macOS lets even the
    /// sandboxed build run what the person put there.
    nonisolated static var applicationScriptsDirectory: URL {
        if let url = try? FileManager.default.url(for: .applicationScriptsDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: false) {
            return url
        }
        // A test binary has no bundle identifier to name the folder by.
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Scripts/com.sglavoie.launchgrid", isDirectory: true)
    }

    /// Whether `fileName` names a script: an AppleScript, or a file that can be run.
    nonisolated static func isScript(_ url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { return false }
        return isAppleScript(url) || fm.isExecutableFile(atPath: url.path)
    }

    nonisolated static func isAppleScript(_ url: URL) -> Bool {
        ["scpt", "applescript"].contains(url.pathExtension.lowercased())
    }

    /// The scripts in the Application Scripts folder, by name.
    nonisolated static func scripts(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { !$0.hasPrefix(".") && isScript(directory.appendingPathComponent($0)) }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The script `fileName` names, which must be directly in the folder.
    func scriptURL(_ fileName: String) throws -> URL {
        guard !fileName.contains("/"), fileName != "..", fileName != "." else { throw Failure.scriptNotFound(fileName) }
        let url = scriptsDirectory.appendingPathComponent(fileName)
        guard Self.isScript(url) else { throw Failure.scriptNotFound(fileName) }
        return url
    }

    /// Starts a background run. Checks that fail at once (a missing script or working folder)
    /// throw; anything later ends the run with `.failed` and comes through `onEnd`.
    func start(_ job: CodeJob, onEnd: @escaping @MainActor @Sendable (RunResult) -> Void) throws -> CodeRun {
        switch job.program {
        case .shell(let command):
            #if APP_STORE
            _ = command
            throw Failure.commandsUnavailable
            #else
            guard Self.commandsAvailable else { throw Failure.commandsUnavailable }
            return try startProcess(URL(fileURLWithPath: "/bin/zsh"), ["-l", "-c", command], job: job, onEnd: onEnd)
            #endif
        case .script(let fileName, let arguments):
            let url = try scriptURL(fileName)
            #if APP_STORE
            return startUserScriptTask(url, arguments, waitingAtMost: .seconds(job.timeout), onEnd: onEnd)
            #else
            // Only macOS may run what's in the folder for a sandboxed app.
            if Sandbox.isActive { return startUserScriptTask(url, arguments, waitingAtMost: .seconds(job.timeout), onEnd: onEnd) }
            // Run here rather than through NSUserUnixTask, whose scripts run in a system
            // service LaunchGrid can't signal: this way Stop and the timeout work.
            if Self.isAppleScript(url) {
                return try startProcess(URL(fileURLWithPath: "/usr/bin/osascript"), [url.path] + arguments, job: job, onEnd: onEnd)
            }
            // A script with no `#!` line can't be run directly ("Exec format error"): like a
            // shell, and the terminal, run it with /bin/sh.
            if Self.needsShell(url) {
                return try startProcess(URL(fileURLWithPath: "/bin/sh"), [url.path] + arguments, job: job, onEnd: onEnd)
            }
            return try startProcess(url, arguments, job: job, onEnd: onEnd)
            #endif
        }
    }

    /// Whether the executable at `url` is a script without a `#!` line: neither one the
    /// kernel can run by its interpreter line nor a Mach-O program.
    nonisolated static func needsShell(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 4), !head.isEmpty else { return true }
        if head.starts(with: [0x23, 0x21]) { return false } // #!
        guard head.count == 4 else { return true }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        // Thin and universal Mach-O, either byte order.
        let machO: Set<UInt32> = [0xfeedface, 0xfeedfacf, 0xcefaedfe, 0xcffaedfe, 0xcafebabe, 0xbebafeca]
        return !machO.contains(magic)
    }

    /// Runs `job` in the background and waits for it to end.
    func runToEnd(_ job: CodeJob, onStart: (@MainActor (CodeRun) -> Void)? = nil) async -> RunResult {
        await withCheckedContinuation { (c: CheckedContinuation<RunResult, Never>) in
            do {
                let run = try start(job) { c.resume(returning: $0) }
                onStart?(run)
            } catch {
                c.resume(returning: RunResult(ending: .failed(error.localizedDescription), endedAt: Date(), output: "", errorOutput: ""))
            }
        }
    }

    #if !APP_STORE
    func startProcess(_ executable: URL, _ arguments: [String], job: CodeJob,
                              onEnd: @escaping @MainActor @Sendable (RunResult) -> Void) throws -> CodeRun {
        let directory = job.workingDirectory.map { ($0 as NSString).expandingTildeInPath } ?? NSHomeDirectory()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure.folderNotFound(directory)
        }
        let run = CodeRun(canStop: true, onEnd: onEnd)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: directory, isDirectory: true)
        process.environment = Self.environment(argument: job.argument)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = run.outputWriter
        process.standardError = run.errorWriter
        run.process = process
        process.terminationHandler = { p in
            run.exited(p.terminationReason == .uncaughtSignal ? .signalled(p.terminationStatus) : .exited(p.terminationStatus))
        }
        run.readOutput()
        do {
            try process.run()
        } catch {
            run.failedToStart(error.localizedDescription)
            return run
        }
        // Only the child holds the write ends now, so the pipes close when it (and anything
        // it left running) is done.
        try? run.outputWriter.close()
        try? run.errorWriter.close()
        run.started(pid: process.processIdentifier, timeout: job.timeout)
        return run
    }

    /// LaunchGrid's environment (the login shell adds the person's own) without its own
    /// variables, plus the argument.
    nonisolated static func environment(argument: String?) -> [String: String] {
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("LAUNCHGRID_") }
        env["LAUNCHGRID_QUERY"] = argument ?? ""
        return env
    }
    #endif

    /// The sandboxed build: macOS runs the script for LaunchGrid, which can neither give it an
    /// environment nor stop it. After `interval` the run ends as timed out: LaunchGrid stops
    /// waiting, though the script may go on running in the system service.
    func startUserScriptTask(_ url: URL, _ arguments: [String], waitingAtMost interval: DispatchTimeInterval,
                             onEnd: @escaping @MainActor @Sendable (RunResult) -> Void) -> CodeRun {
        let run = CodeRun(canStop: false, onEnd: onEnd)
        run.readOutput()
        run.waitAtMost(interval)
        do {
            if Self.isAppleScript(url) {
                try scriptTasks.appleScript(url, arguments) { result, error in
                    if let result { run.append(result + "\n", isError: false) }
                    if let error { run.append(error + "\n", isError: true) }
                    run.closeWriters()
                    run.exited(error == nil ? .exited(0) : .failed(nil))
                }
            } else {
                try scriptTasks.unix(url, arguments, run.outputWriter, run.errorWriter) { error in
                    // The task holds its own copies of the write ends; once it's done,
                    // LaunchGrid's go too, so the pipes reach their end.
                    run.closeWriters()
                    // It reports a failure without the script's exit status.
                    run.exited(error == nil ? .exited(0) : .failed(nil))
                }
            }
        } catch {
            run.closeWriters()
            run.failedToStart(error.localizedDescription)
        }
        return run
    }

    nonisolated static func scriptError(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        return (info[NSAppleScript.errorMessage] as? String) ?? (info[NSLocalizedFailureReasonErrorKey] as? String)
            ?? error.localizedDescription
    }
}
