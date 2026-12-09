import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// How many times a run ended, and with what.
@MainActor final class EndCount {
    var count = 0
    var results: [RunResult] = []
}

/// Script tasks that never call back, or call back after a delay; a Unix one prints `early`
/// at once and `late` as it calls back, through its own copy of the output pipe.
final class FakeScriptTasks: @unchecked Sendable {
    let lock = NSLock()
    var _callBackAfter: Double?
    var _lateCallbacks = 0
    var descriptors: [Int32] = []

    var callBackAfter: Double? {
        get { lock.withLock { _callBackAfter } }
        set { lock.withLock { _callBackAfter = newValue } }
    }
    var lateCallbacks: Int {
        get { lock.withLock { _lateCallbacks } }
        set { lock.withLock { _lateCallbacks = newValue } }
    }

    func later(_ body: @escaping @Sendable () -> Void) {
        guard let delay = callBackAfter else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
            if delay > 0 { self.lock.withLock { self._lateCallbacks += 1 } }
            body()
        }
    }

    var tasks: UserScriptTasks {
        UserScriptTasks(
            unix: { _, _, output, _, done in
                let fd = dup(output.fileDescriptor)
                self.lock.withLock { self.descriptors.append(fd) }
                _ = "early\n".withCString { write(fd, $0, strlen($0)) }
                self.later {
                    _ = "late\n".withCString { write(fd, $0, strlen($0)) }
                    self.close(fd)
                    done(nil)
                }
            },
            appleScript: { _, _, done in
                self.later { done("late result", nil) }
            })
    }

    func close(_ fd: Int32) {
        let open = lock.withLock { () -> Bool in
            guard let i = descriptors.firstIndex(of: fd) else { return false }
            descriptors.remove(at: i)
            return true
        }
        if open { Darwin.close(fd) }
    }

    /// What never called back lets go of its pipes.
    func closeAll() {
        for fd in lock.withLock({ descriptors }) { close(fd) }
    }
}

/// What `AppState` keeps and says about commands and scripts running in the background.
@MainActor @Suite(.tempDir) struct RunStateTests {
    func state(with actions: [Action]) -> AppState {
        let state = makeState(["Notes"])
        state.apply { g in for a in actions { g.appendToFirstFree([.action(a)]) } }
        state.toastDuration = .seconds(60)
        return state
    }

    func waitUntil(_ condition: @MainActor () -> Bool, seconds: Double = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { Issue.record("timed out waiting"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func aMissingScriptShowsAsUnavailable() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RunState-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("here.sh")
        try Data("#!/bin/sh\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        let here = Action(name: "Here", kind: .userScript(fileName: "here.sh", arguments: [], runMode: .background))
        let gone = Action(name: "Gone", kind: .userScript(fileName: "gone.sh", arguments: [], runMode: .background))
        let s = state(with: [here, gone])
        s.actionRunner = ActionRunner(scriptsDirectory: dir)
        #expect(s.unavailableReason(gone) == nil, "not looked at yet")
        await s.refreshScripts()
        #expect(s.unavailableReason(here) == nil)
        #expect(s.unavailableReason(gone) == "Script not found: gone.sh")
    }

    #if APP_STORE
    @Test func aCommandStaysInTheLayoutButCannotRun() {
        let ls = Action(name: "List", kind: .shell(command: "ls", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        let s = state(with: [ls])
        #expect(s.grid.allActions.map(\.name) == ["List"])
        #expect(s.unavailableReason(ls) != nil)
        s.isShown = true
        s.run(ls, argument: nil)
        #expect(s.toast?.hasPrefix("Could not run List: Commands run only") == true)
        #expect(s.runningActions.isEmpty)
    }
    #else
    func command(_ name: String, _ command: String, timeout: Int? = nil) -> Action {
        Action(name: name, kind: .shell(command: command, runMode: .background, workingDirectory: nil, timeoutSeconds: timeout))
    }

    @Test func aRunIsFollowedToItsEndAndKept() async throws {
        let ok = command("Fine", "sleep 0.3; printf done")
        let s = state(with: [ok])
        s.isShown = true
        s.run(ok, argument: nil)
        #expect(s.runningActions[ok.id]?.runs.count == 1)
        try await waitUntil { s.runningActions.isEmpty }
        #expect(s.lastRun[ok.id]?.ending == .exited(0))
        #expect(s.lastRun[ok.id]?.output == "done")
        #expect(s.toast == "Fine finished")
        #expect(MenuEntry.item(.action(ok), state: s).map(\.title).contains("Show Last Output…"))
        #expect(!MenuEntry.item(.action(ok), state: s).map(\.title).contains("Stop"))
    }

    @Test func aSuccessWhileHiddenSaysNothing() async throws {
        let ok = command("Fine", "true")
        let s = state(with: [ok])
        var errors: [String] = []
        s.onError = { title, _ in errors.append(title) }
        s.run(ok, argument: nil)
        try await waitUntil { s.lastRun[ok.id] != nil }
        #expect(s.toast == nil)
        #expect(errors.isEmpty)
    }

    @Test func aFailureSaysTheFirstLineOfItsErrors() async throws {
        let bad = command("Broken", "echo 'no such thing' >&2; echo second >&2; exit 2")
        let s = state(with: [bad])
        s.isShown = true
        s.run(bad, argument: nil)
        try await waitUntil { s.lastRun[bad.id] != nil }
        #expect(s.toast == "Broken failed: exit status 2: no such thing")
        // Hidden: an alert instead.
        var errors: [(String, String)] = []
        s.onError = { errors.append(($0, $1)) }
        s.isShown = false
        s.run(bad, argument: nil)
        try await waitUntil { !errors.isEmpty }
        #expect(errors.first?.0 == "Broken failed")
        #expect(errors.first?.1 == "exit status 2: no such thing")
    }

    @Test func stopFromTheMenuEndsItAsStopped() async throws {
        let long = command("Long", "sleep 30")
        let s = state(with: [long])
        s.isShown = true
        s.run(long, argument: nil)
        let menu = MenuEntry.item(.action(long), state: s)
        guard case .action(let stop)? = menu.first(where: { $0.title == "Stop" })?.kind else {
            Issue.record("no Stop in \(menu.map(\.title))"); return
        }
        stop()
        try await waitUntil { s.runningActions.isEmpty }
        #expect(s.lastRun[long.id]?.ending == .stopped)
        #expect(s.toast == "Stopped Long")
    }

    @Test func runningAgainAsksFirst() async throws {
        let long = command("Long", "sleep 30")
        let s = state(with: [long])
        var asked = 0
        var answer = false
        s.onConfirmRunAgain = { _ in asked += 1; return answer }
        s.run(long, argument: nil)
        s.run(long, argument: nil)
        #expect(asked == 1)
        #expect(s.runningActions[long.id]?.runs.count == 1)
        answer = true
        s.run(long, argument: nil)
        #expect(asked == 2)
        #expect(s.runningActions[long.id]?.runs.count == 2)
        s.stopAllRuns()
        try await waitUntil { s.runningActions.isEmpty }
        #expect(s.lastRun[long.id]?.ending == .stopped)
    }

    @Test func aTimeoutIsAFailure() async throws {
        let slow = command("Slow", "sleep 5", timeout: 1)
        let s = state(with: [slow])
        s.isShown = true
        s.run(slow, argument: nil)
        try await waitUntil { s.lastRun[slow.id] != nil }
        #expect(s.lastRun[slow.id]?.ending == .timedOut)
        #expect(s.toast == "Slow failed: timed out")
    }

    @Test func theEditorTestWaitsForABackgroundRun() async throws {
        let s = state(with: [])
        let error = await s.test(command("Bad", "exit 3"), argument: nil)
        #expect(error?.localizedDescription == "exit status 3")
        #expect(await s.test(command("Good", "true"), argument: nil) == nil)
    }

    /// The pids a long command wrote: its child `sleep` and the shell itself.
    func longTestCommand(_ pidFile: URL) -> String {
        "sleep 60 & echo $! > '\(pidFile.path)'; echo $$ >> '\(pidFile.path)'; wait"
    }

    func pids(in file: URL) -> [pid_t] {
        ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
    }

    @Test func editorTestRunsAreStoppedOnShutdown() async throws {
        let s = state(with: [])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // A draft never saved, tested straight from the state.
        let direct = dir.appendingPathComponent("direct")
        let waiting = Task { await s.test(command("Long", longTestCommand(direct)), argument: nil) }
        // A new action in an editor that's closed while its Test waits.
        let fromEditor = dir.appendingPathComponent("editor")
        var model: ActionEditorModel? = ActionEditorModel(action: nil, pageID: nil, others: [])
        model?.fill("name", "Long Too")
        model?.fill("kind", "command")
        model?.fill("command", longTestCommand(fromEditor))
        let editorTest = Task { [model] in await model?.test(with: s); return model?.testResult }
        model = nil
        s.actionEditor = nil

        try await waitUntil { s.testRuns.count == 2 && pids(in: direct).count == 2 && pids(in: fromEditor).count == 2 }
        let all = pids(in: direct) + pids(in: fromEditor)
        #expect(all.allSatisfy { kill($0, 0) == 0 })

        s.stopAllRuns()
        let error = await waiting.value
        #expect(error?.localizedDescription == "stopped")
        #expect(await editorTest.value == "Could not run it: stopped")
        #expect(s.testRuns.isEmpty)
        try await waitUntil { all.allSatisfy { kill($0, 0) != 0 } }
        // Nothing was saved along the way.
        #expect(s.grid.allActions.isEmpty)
        #expect(s.lastRun.isEmpty)
    }
    #endif
}

/// The editor's Command and Script kinds.
@MainActor @Suite struct CodeEditorTests {
    @Test func aScriptIsChosenWithItsArgumentsOnePerLine() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.fill("name", "Tag")
        model.fill("kind", "script")
        #expect(model.errors == ["Choose a script."])
        model.fill("script", "tag.sh")
        model.fill("arguments", "--name\\n{query}\\n\\n")
        #expect(model.errors.isEmpty)
        #expect(model.draft?.kind == .userScript(fileName: "tag.sh", arguments: ["--name", "{query}"], runMode: .background))
        #expect(model.draft?.kind.takesArgument == true)
        model.scripts = ["other.sh"]
        model.scriptsLoaded = true
        #expect(model.warnings == ["Script not found: tag.sh"])
        let reopened = ActionEditorModel(action: model.draft, pageID: nil, others: [])
        #expect(reopened.kind == .script)
        #expect(reopened.argumentsText == "--name\n{query}")
    }

    @Test func argumentsTheLinesCannotShowAreKeptUntilTheyAreEdited() {
        let kind = ActionKind.userScript(fileName: "tag.sh", arguments: ["--sep", "", "two\nlines", "{query}"], runMode: .background)
        let model = ActionEditorModel(action: Action(name: "Tag", kind: kind), pageID: nil, others: [])
        model.fill("name", "Tagged")
        #expect(model.draft?.kind == kind, "a name change leaves the arguments as they were")
        model.argumentsText = "a\r\nb\rc\n\n"
        #expect(model.draft?.kind == .userScript(fileName: "tag.sh", arguments: ["a", "b", "c"], runMode: .background))
    }

    #if APP_STORE
    @Test func aCommandCannotBeMadeButOneInTheLayoutIsKept() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.fill("name", "List")
        model.fill("kind", "command")
        #expect(model.errors.contains(ActionRunner.Failure.commandsUnavailable.message))
        let existing = Action(name: "List", kind: .shell(command: "ls", runMode: .terminal, workingDirectory: nil, timeoutSeconds: 5))
        let editing = ActionEditorModel(action: existing, pageID: nil, others: [])
        editing.fill("name", "List All")
        #expect(editing.errors.isEmpty)
        #expect(editing.draft?.kind == existing.kind)
        editing.fill("runmode", "terminal")
        editing.fill("kind", "script")
        editing.fill("script", "a.sh")
        // The test runner isn't sandboxed, so a terminal is still on offer here.
        #expect(editing.errors == (Sandbox.isActive ? [ActionRunner.Failure.terminalUnavailable.message] : []))
    }
    #else
    @Test func aCommandKeepsItsFields() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.fill("name", "Build")
        model.fill("kind", "command")
        #expect(model.errors == ["Enter a command."])
        model.fill("command", "make {query}")
        model.fill("runmode", "terminal")
        model.fill("workdir", "/tmp")
        model.fill("timeout", "120")
        #expect(model.errors.isEmpty)
        let kind = ActionKind.shell(command: "make {query}", runMode: .terminal, workingDirectory: "/tmp", timeoutSeconds: 120)
        #expect(model.draft?.kind == kind)
        model.fill("timeout", "60")
        model.fill("workdir", "")
        #expect(model.draft?.kind == .shell(command: "make {query}", runMode: .terminal, workingDirectory: nil, timeoutSeconds: nil))
        let reopened = ActionEditorModel(action: Action(name: "Build", kind: kind), pageID: nil, others: [])
        #expect((reopened.command, reopened.runMode, reopened.workingDirectory, reopened.timeout) == ("make {query}", .terminal, "/tmp", 120))
    }
    #endif
}

/// A value set from a closure that outlives the test's own scope.
final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}
