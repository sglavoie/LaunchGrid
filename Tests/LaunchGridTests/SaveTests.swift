import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct SaveTests {
    @Test(arguments: [false, true])
    func aFailedBackupRefreshIsReportedWithoutCallingTheLayoutSaveFailed(reportImmediately: Bool) throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        let backup = state.store.backupURL
        // A directory at the backup path makes the final backup rename fail, while the
        // current layout can still be written beside it.
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        var warnings: [(String, String)] = []
        state.onError = { warnings.append(($0, $1)) }
        state.apply { $0.rename(a.id, to: "B") }

        #expect(state.saveNow(reportingFailure: reportImmediately))
        #expect(state.lastSaveError == nil)
        #expect(try state.store.load().allApps.first?.title == "B")
        #expect(!FileManager.default.fileExists(atPath: state.store.dailyBackupURL(day: GridStore.day(of: Date())).path),
                "a directory in place of the backup must not enter daily rotation")
        #expect(warnings.count == (reportImmediately ? 1 : 0))
        state.reportLastBackupFailure() // after a hidden save, or a duplicate notification
        #expect(warnings.count == 1)
        #expect(warnings[0].0.contains("backup"))
        #expect(warnings[0].1.contains("saved"))

        try FileManager.default.removeItem(at: backup)
        state.apply { $0.rename(a.id, to: "C") }
        #expect(state.saveNow())
        #expect(try state.store.loadBackup().allApps.first?.title == "B")
        state.reportLastBackupFailure()
        #expect(warnings.count == 1, "a successful refresh clears the old warning")
    }

    @Test func aBackupFailureOnAQuitBySignalIsOnlyLogged() throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        try FileManager.default.createDirectory(at: state.store.backupURL, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        var warnings = 0
        state.onError = { _, _ in warnings += 1 }
        state.apply { $0.rename(a.id, to: "B") }
        #expect(state.saveNow(reportingFailure: false))
        state.reportLastBackupFailure(forceAlert: true, logOnly: true)
        #expect(warnings == 0)
    }

    @Test func anOlderBackupWarningCannotArriveAfterANewerSuccessfulSave() async throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        let backup = state.store.backupURL
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "B") }
        var warnings = 0
        state.onError = { _, _ in warnings += 1 }
        var olderDone = false
        state.saveInBackground(reportingFailure: false) { _ in olderDone = true }
        state.writer.queue.async { try? FileManager.default.removeItem(at: backup) }
        // This blocks the main actor until both writes finish. The older write's completion
        // reaches it afterward, even though its backup failed before the newer one succeeded.
        #expect(state.saveNow(reportingFailure: false))
        while !olderDone { try await Task.sleep(for: .milliseconds(10)) }
        state.reportLastBackupFailure()
        #expect(warnings == 0)
        #expect(try state.store.loadBackup().allApps.first?.title == "B")
    }

    func savedTitles(_ state: AppState) throws -> [String] {
        try GridStore.decode(Data(contentsOf: state.store.url)).allApps.map(\.title)
    }

    @Test func changesAreSavedShortlyAfterAndFlushedOnQuit() async throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        #expect(try savedTitles(state) == ["A"], "saves are debounced")
        // Half a second after the change; waits longer on a busy machine rather than fail.
        for _ in 0..<30 where try savedTitles(state) != ["Renamed"] { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try savedTitles(state) == ["Renamed"])

        state.apply { $0.rename(a.id, to: "Again") }
        state.saveNow(reportingFailure: false) // what quitting does
        #expect(try savedTitles(state) == ["Again"])
    }

    @Test func aDelayedSaveIsRecordedAndItsFailureReported() async throws {
        let state = makeState(["A"])
        state.saveNow()
        var errors = 0
        state.onError = { _, _ in errors += 1 }
        let a = try #require(state.grid.allApps.first)
        let folder = state.store.url.deletingLastPathComponent().path
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.saveInBackground() // as the delayed save after a change does: no completion
        for _ in 0..<50 where errors == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(errors == 1)
        #expect(state.lastSaveError != nil)
    }

    @Test func aFailedSaveCoveredByALaterOneOfTheSameGridIsNotReported() async throws {
        let state = makeState(["A"])
        state.saveNow()
        var errors = 0
        state.onError = { _, _ in errors += 1 }
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        let folder = state.store.url.deletingLastPathComponent().path
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        // As hiding does while the delayed save is under way: the same grid queued twice, the
        // first write failing and the second one working.
        var results: [Bool] = []
        state.saveInBackground { results.append($0) }
        state.writer.queue.async { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        state.saveInBackground { results.append($0) }
        for _ in 0..<50 where results.count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(results == [true, true])
        #expect(errors == 0)
        #expect(state.lastSaveError == nil)
        #expect(try savedTitles(state) == ["Renamed"])
    }

    @Test func backgroundSavesLandInOrderWithOnesMadeAtOnce() async throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "One") }
        let first = await withCheckedContinuation { done in state.saveInBackground { done.resume(returning: $0) } }
        #expect(first)
        #expect(try savedTitles(state) == ["One"])

        state.apply { $0.rename(a.id, to: "Two") }
        var finished: Bool?
        state.saveInBackground { finished = $0 }
        state.apply { $0.rename(a.id, to: "Three") }
        #expect(state.saveNow(reportingFailure: false), "quitting waits for the one under way")
        #expect(try savedTitles(state) == ["Three"])
        for _ in 0..<50 where finished == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(finished == true)
        #expect(try savedTitles(state) == ["Three"], "the older save didn't land after it")
        #expect(state.saveNow(), "nothing left to write")
    }

    @Test func anUnchangedGridIsNotSavedAgain() throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.saveNow()
        state.saveNow() // as each hide and quitting do
        #expect(try savedTitles(state) == ["Renamed"])
        #expect(try state.store.loadBackup().allApps.map(\.title) == ["A"], "still the save before it")

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        reopened.saveNow()
        #expect(try reopened.store.loadBackup().allApps.map(\.title) == ["A"], "nothing changed since loading")
    }

    @Test func exclusionsChosenBeforeTheFirstLayoutAreKept() {
        let url = TempDir.url.appendingPathComponent("grid.json")
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        state.catalogScanned(["A", "B"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B")])
        state.saveNow()

        let reopened = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(!reopened.hasGridFile, "the welcome window still has to make the layout")
        #expect(reopened.grid.removedBundleIDs == ["com.test.B"])
    }

    @Test func anUnreadableLayoutThatCannotBeMovedAsideIsNotSavedOver() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data("not json".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(state.loadProblem?.backup == url)

        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(installed("A").makeRef())])]))
        #expect(!state.saveNow(reportingFailure: false), "not saved, so quitting asks first")
        #expect(state.lastSaveError != nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "not json")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.removeItem(at: url) // the user moved it away
        state.saveNow()
        #expect(try savedTitles(state) == ["A"])
    }

    @Test func recoveryNamesDoNotCollideWithinOneSecond() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        let original = Data("not json".utf8)
        try original.write(to: url)
        let now = Int(Date().timeIntervalSince1970)
        for second in (now - 2)...(now + 30) {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("grid.corrupt-\(second).json"),
                                                    withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("grid.partial-\(second).json"),
                                                    withIntermediateDirectories: true)
        }
        let first = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let firstCopy = try #require(first.loadProblem?.backup)
        try original.write(to: url)
        let second = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let secondCopy = try #require(second.loadProblem?.backup)
        #expect(firstCopy != secondCopy)
        #expect(try Data(contentsOf: firstCopy) == original)
        #expect(try Data(contentsOf: secondCopy) == original)

        let partial = Data(#"{"pages":[{"items":[{"type":"app","app":{"name":"No path"}},{"type":"app","app":{"path":"/Applications/A.app"}}]}]}"#.utf8)
        try partial.write(to: url)
        let repaired = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let partialCopy = try #require(repaired.recoveryNotice?.file)
        #expect(repaired.loadProblem == nil)
        #expect(try Data(contentsOf: partialCopy) == partial)
    }
}

@MainActor @Suite(.tempDir) struct WelcomeExclusionTests {
    @Test(arguments: [false, true])
    func removingEveryAppDoesNotRestartSetup(legacy: Bool) throws {
        let state = makeState(["A"])
        if legacy {
            var old = state.grid
            old.hasCreatedLayout = false
            try state.store.save(old)
        }
        let editing = legacy ? AppState(prefs: testPreferences(), store: state.store) : state
        editing.remove(editing.grid.allApps.map(\.id))
        #expect(editing.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(reopened.hasGridFile, "an intentionally empty layout has already completed setup")
        #expect(reopened.grid.allApps.isEmpty)
        reopened.catalogScanned([installed("A"), installed("B")])
        #expect(reopened.grid.allApps.map(\.name) == ["B"], "new apps still reconcile into the existing layout")
    }

    @Test func anExplicitlyEmptyLayoutSurvivesRelaunch() {
        let state = makeState()
        state.apply { $0.setPageTitle(0, "Work") }
        #expect(state.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(reopened.hasGridFile)
        #expect(reopened.grid.pages.first?.title == "Work")
    }

    @Test func savedWelcomeChoicesStillNeedSetup() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.chooseApps(include: [], exclude: [installed("A")])
        #expect(state.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(!reopened.hasGridFile)
        #expect(reopened.grid.isExcluded(installed("A")))
    }

    @Test func includingTheLastExcludedAppAgainIsSaved() {
        let url = TempDir.url.appendingPathComponent("grid.json")
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        state.catalogScanned(["A", "B"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B")])
        state.saveNow()
        state.chooseApps(include: [installed("B")], exclude: [])
        state.saveNow()

        let reopened = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(reopened.grid.removedBundleIDs.isEmpty)
    }
}
