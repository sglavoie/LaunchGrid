import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

extension ActionRunnerTests {
    #if !APP_STORE

    // MARK: Running

    func run(_ command: String, timeout: Int? = nil, directory: String? = nil, argument: String? = nil) async throws -> RunResult {
        guard case .code(let job) = try ActionRunner.plan(shell(command, timeout: timeout, directory: directory), argument: argument) else {
            throw CocoaError(.featureUnsupported)
        }
        return await ActionRunner().runToEnd(job)
    }

    @Test func trueSucceeds() async throws {
        let result = try await run("true")
        #expect(result.ending == .exited(0))
        #expect(result.succeeded)
    }

    @Test func falseFailsWithItsExitStatus() async throws {
        let result = try await run("echo 'went wrong' >&2; echo more >&2; false")
        #expect(result.ending == .exited(1))
        #expect(result.exitStatus == 1)
        #expect(!result.succeeded)
        #expect(result.errorOutput == "went wrong\nmore\n")
        #expect(result.summary == "exit status 1: went wrong")
    }

    @Test func outputIsCapturedAndKeptToItsLast4KB() async throws {
        let short = try await run("printf hello")
        #expect(short.output == "hello")
        let long = try await run("printf 'a%.0s' {1..5000}; printf END; printf 'e%.0s' {1..6000} >&2")
        #expect(long.output.utf8.count == RunResult.tailLimit)
        #expect(long.output.hasSuffix("aaaEND"))
        #expect(long.errorOutput.utf8.count == RunResult.tailLimit)
    }

    @Test func aCutInsideACharacterStartsAtTheNextOne() async throws {
        // 4097 bytes, "é" then 2048 more: keeping 4096 starts inside the first; it's dropped.
        let result = try await run(#"printf '\303\251%.0s' {1..2049}"#)
        #expect(result.output.count == 2048, "\(result.output.count) \(result.ending)")
        #expect(result.output == String(repeating: "é", count: 2048))
    }

    /// A child the command leaves running keeps its output pipes: once the run ends, what it
    /// prints is read and dropped, so it isn't killed for writing to a closed pipe.
    @Test func aChildLeftRunningOutlivesTheRunAndKeepsPrinting() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("after")
        let result = try await run("(sleep 2; echo late; echo late >&2; touch \(ActionRunner.shellQuoted(marker.path))) & exit 0")
        #expect(result.ending == .exited(0))
        try await Task.sleep(for: .seconds(3))
        #expect(FileManager.default.fileExists(atPath: marker.path))
    }

    /// Stopped at its timeout, well before the command would end: the bound leaves room for a
    /// busy CI machine.
    @Test func aRunOverItsTimeoutIsStopped() async throws {
        let clock = ContinuousClock()
        let start = clock.now
        let result = try await run("sleep 300", timeout: 1)
        #expect(result.ending == .timedOut)
        #expect(clock.now - start < .seconds(60))
        #expect(result.summary == "timed out")
    }

    /// The child waits a while before acting, so a busy machine stops the run before it does.
    @Test func stoppingEndsWhatTheCommandStartedToo() async throws {
        let marker = try temporaryFolder().appendingPathComponent("survived")
        let runner = ActionRunner()
        guard case .code(let job) = try ActionRunner.plan(shell("(sleep 6; touch \(ActionRunner.shellQuoted(marker.path))) & wait"), argument: nil) else {
            Issue.record("not code"); return
        }
        let result = await withCheckedContinuation { (c: CheckedContinuation<RunResult, Never>) in
            do {
                let run = try runner.start(job) { c.resume(returning: $0) }
                #expect(run.canStop)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run.stop() }
            } catch { Issue.record(error) }
        }
        #expect(result.ending == .stopped)
        try await Task.sleep(for: .seconds(6.5))
        #expect(!FileManager.default.fileExists(atPath: marker.path), "the background child kept running")
    }

    /// The editor warns about characters that would make a command read differently from what
    /// runs, without refusing to save it.
    @Test func theEditorWarnsAboutHiddenCharacters() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.fill("name", "Clean")
        model.fill("kind", "command")
        model.fill("command", "echo ok")
        #expect(model.warnings.isEmpty)
        model.fill("command", "echo ok #\u{202E}fr- mr")
        #expect(model.errors.isEmpty)
        #expect(model.warnings.count == 1)
        #expect(model.warnings.first?.contains("U+202E") == true)
    }

    /// As LaunchGrid quits, a command that ignores SIGTERM is killed before it returns: a
    /// SIGKILL scheduled for later would never be sent once LaunchGrid has exited.
    @Test(.timeLimit(.minutes(1))) func stoppingAllAtQuitKillsWhatIgnoresSIGTERM() async throws {
        let pidFile = try temporaryFolder().appendingPathComponent("pid")
        let runner = ActionRunner()
        let command = "trap '' TERM; echo $$ > \(ActionRunner.shellQuoted(pidFile.path)); while :; do sleep 0.1; done"
        guard case .code(let job) = try ActionRunner.plan(shell(command), argument: nil) else {
            Issue.record("not code"); return
        }
        let shell = Box<ProcessTree.Member?>(nil)
        let result = await withCheckedContinuation { (c: CheckedContinuation<RunResult, Never>) in
            do {
                let run = try runner.start(job) { c.resume(returning: $0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    let pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    shell.value = pid.flatMap(ProcessTree.Member.init)
                    CodeRun.stopAll([run], grace: 0.3)
                }
            } catch { Issue.record(error) }
        }
        #expect(result.ending == .stopped)
        let member = try #require(shell.value, "the command never wrote its process ID")
        #expect(!member.isRunning, "the command outlived stopAll")
    }

    /// A process that ended is no longer the member found before, so a signal sent later can't
    /// reach another process given its ID since.
    @Test func aMemberThatEndedIsntSignalled() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        let member = try #require(ProcessTree.Member(process.processIdentifier))
        #expect(member.isRunning)
        process.terminate()
        process.waitUntilExit()
        #expect(!member.isRunning)
        #expect(ProcessTree.Member(-1) == nil)
    }

    @Test func theArgumentIsInTheEnvironment() async throws {
        let result = try await run("printf '%s' \"$LAUNCHGRID_QUERY\"", argument: "it's $(x)")
        #expect(result.output == "it's $(x)")
        let none = try await run("printf '[%s]' \"${LAUNCHGRID_QUERY-unset}\"")
        #expect(none.output == "[]")
    }

    @Test func itRunsInTheWorkingFolderOrHome() async throws {
        let dir = try temporaryFolder()
        let inFolder = try await run("pwd", directory: dir.path)
        #expect(inFolder.output.hasSuffix("/\(dir.lastPathComponent)\n"), "\(inFolder)")
        let inHome = try await run("pwd")
        #expect(inHome.output == NSHomeDirectory() + "\n", "\(inHome)")
        let missing = try await run("pwd", directory: dir.appendingPathComponent("gone").path)
        #expect(missing.ending == .failed(ActionRunner.Failure.folderNotFound(dir.appendingPathComponent("gone").path).message))
    }

    @Test func aTerminalCommandFileDeletesItselfAndKeepsTheArgumentQuoted() throws {
        let file = try ActionRunner.writeCommandFile("echo {query}", directory: "/tmp/it's", argument: "a'b")
        defer { try? FileManager.default.removeItem(at: file) }
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(file.pathExtension == "command")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains(#"rm -f -- "$0""#))
        #expect(text.contains(#"cd -- '/tmp/it'\''s'"#))
        #expect(text.contains(#"export LAUNCHGRID_QUERY='a'\''b'"#))
    }

    #endif

    // MARK: User scripts (both builds)

    @Test func aUserScriptRunsFromTheScriptsFolderWithItsArguments() async throws {
        let dir = try temporaryFolder()
        try script(dir, "greet.sh", "#!/bin/sh\nprintf '%s|' \"$@\"\necho oops >&2\nexit 0\n")
        try script(dir, "fail.sh", "#!/bin/sh\necho 'no luck' >&2\nexit 4\n")
        let runner = ActionRunner(scriptsDirectory: dir)
        let plan = try ActionRunner.plan(.userScript(fileName: "greet.sh", arguments: ["hi", "{query}"], runMode: .background), argument: "it's me")
        guard case .code(let job) = plan else { Issue.record("not code"); return }
        let result = await runner.runToEnd(job)
        #expect(result.ending == .exited(0))
        #expect(result.output == "hi|it's me|")
        #expect(result.errorOutput == "oops\n")

        let failed = await runner.runToEnd(CodeJob(program: .script(fileName: "fail.sh", arguments: []), argument: nil,
                                                    workingDirectory: nil, timeout: 60, mode: .background))
        #expect(!failed.succeeded)
        #expect(failed.firstErrorLine == "no luck")

        let missing = await runner.runToEnd(CodeJob(program: .script(fileName: "gone.sh", arguments: []), argument: nil,
                                                     workingDirectory: nil, timeout: 60, mode: .background))
        #expect(missing.ending == .failed("Script not found: gone.sh"))
    }

    /// An executable script with no `#!` line runs with /bin/sh, as it does in a terminal,
    /// rather than failing with "Exec format error". Programs and `#!` scripts run directly.
    @Test func aScriptWithoutAnInterpreterLineRunsWithTheShell() async throws {
        let dir = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try script(dir, "plain", "printf '%s|' \"$@\"\n")
        try script(dir, "empty", "")
        try script(dir, "bang.sh", "#!/bin/sh\necho bang\n")
        #expect(ActionRunner.needsShell(dir.appendingPathComponent("plain")))
        #expect(ActionRunner.needsShell(dir.appendingPathComponent("empty")))
        #expect(!ActionRunner.needsShell(dir.appendingPathComponent("bang.sh")))
        #expect(!ActionRunner.needsShell(URL(fileURLWithPath: "/bin/ls")))
        // The Mac App Store build hands scripts to macOS, which runs only those it can exec.
        #if !APP_STORE
        let runner = ActionRunner(scriptsDirectory: dir)
        let result = await runner.runToEnd(CodeJob(program: .script(fileName: "plain", arguments: ["a b", "c"]), argument: nil,
                                                   workingDirectory: nil, timeout: 60, mode: .background))
        #expect(result.ending == .exited(0), "\(result)")
        #expect(result.output == "a b|c|")
        let empty = await runner.runToEnd(CodeJob(program: .script(fileName: "empty", arguments: []), argument: nil,
                                                  workingDirectory: nil, timeout: 60, mode: .background))
        #expect(empty.ending == .exited(0))
        #endif
    }

    /// The sandboxed build can't stop a script macOS runs for it, but stops waiting at its
    /// timeout: the run ends once, as timed out, whether the task never calls back or calls
    /// back (with more output) afterwards. A run that never ended would hang: the time limit
    /// catches that, where timing each run fails on a busy CI machine.
    @Test(.timeLimit(.minutes(1))) func sandboxUserScriptTimeoutCompletesExactlyOnce() async throws {
        let dir = try temporaryFolder()
        try script(dir, "hang.sh", "#!/bin/sh\n")
        try Data().write(to: dir.appendingPathComponent("hang.applescript"))
        let tasks = FakeScriptTasks()
        let runner = ActionRunner(scriptsDirectory: dir)
        runner.scriptTasks = tasks.tasks
        defer { tasks.closeAll() }

        for name in ["hang.sh", "hang.applescript"] {
            for callsBackLate in [false, true] {
                tasks.callBackAfter = callsBackLate ? 0.4 : nil
                let ends = EndCount()
                var started: CodeRun?
                let result = await withCheckedContinuation { (c: CheckedContinuation<RunResult, Never>) in
                    let run = runner.startUserScriptTask(dir.appendingPathComponent(name), ["a"], waitingAtMost: .milliseconds(150)) { r in
                        ends.count += 1
                        ends.results.append(r)
                        if ends.count == 1 { c.resume(returning: r) }
                    }
                    #expect(!run.canStop)
                    run.stop()
                    started = run
                }
                let label = "\(name) late: \(callsBackLate)"
                #expect(result.ending == .timedOut, "\(label)")
                #expect(result.summary == "timed out", "\(label)")
                if name == "hang.sh" { #expect(result.output == "early\n", "\(label)") }
                // Past the late callback (and the 1 s grace an exit allows for output).
                try await Task.sleep(for: .seconds(1.6))
                #expect(ends.count == 1, "\(label)")
                #expect(ends.results.allSatisfy { $0.ending == .timedOut && !$0.output.contains("late") }, "\(label)")
                #expect(tasks.lateCallbacks == (callsBackLate ? 1 : 0), "\(label)")
                tasks.lateCallbacks = 0
                started?.stop()
            }
        }

        // A task that ends before the deadline keeps its own ending; the deadline does nothing.
        tasks.callBackAfter = 0
        let quick = await withCheckedContinuation { (c: CheckedContinuation<RunResult, Never>) in
            _ = runner.startUserScriptTask(dir.appendingPathComponent("hang.applescript"), [], waitingAtMost: .milliseconds(300)) { c.resume(returning: $0) }
        }
        #expect(quick.ending == .exited(0))
        #expect(quick.output == "late result\n")

        #if APP_STORE
        // Through `start`, as the sandboxed build runs every script, with the job's timeout.
        tasks.callBackAfter = nil
        let job = CodeJob(program: .script(fileName: "hang.sh", arguments: []), argument: nil,
                          workingDirectory: nil, timeout: 1, mode: .background)
        let waited = await runner.runToEnd(job)
        #expect(waited.ending == .timedOut)
        #endif
    }

    // MARK: Helpers

    func temporaryFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ActionRunnerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func script(_ dir: URL, _ name: String, _ text: String) throws {
        let url = dir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
