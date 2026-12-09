import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite struct LayoutOpenQueueTests {
    @Test func everyFileWaitsForThePreviousLoadIncludingFilesOpenedBeforeTheScan() {
        let urls = ["A", "B", "C"].map { URL(fileURLWithPath: "/tmp/\($0).launchgrid") }
        var opened: [URL] = []
        var completions: [@MainActor () -> Void] = []
        var emptyCalls = 0
        let queue = LayoutOpenQueue(open: { url, finished in
            opened.append(url)
            completions.append(finished)
        }, onEmpty: { emptyCalls += 1 })

        queue.enqueue(Array(urls.prefix(2)))
        #expect(opened.isEmpty)
        queue.becomeReady()
        #expect(opened == [urls[0]])
        queue.enqueue([urls[2]])
        #expect(opened == [urls[0]], "a second Finder event waits for the active load")
        completions[0]()
        #expect(opened == Array(urls.prefix(2)))
        #expect(emptyCalls == 0)
        completions[1]()
        #expect(opened == urls)
        #expect(emptyCalls == 0)
        completions[2]()
        #expect(emptyCalls == 1, "the welcome window is considered after all files finish")
    }
}

@MainActor @Suite(.tempDir) struct LayoutReplacementTests {
    @Test func aCustomizedEmptyLayoutNeedsConfirmationBeforeImport() {
        let state = makeState()
        state.apply { $0.setPageTitle(0, "Work") }
        state.newPage()

        #expect(state.grid.allApps.isEmpty)
        #expect(state.grid.pages.count == 2)
        #expect(AppDelegate.shouldConfirmReplacingLayout(state))
    }

    @Test func welcomeChoicesDoNotPromptBeforeTheFirstLayout() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.catalogScanned([installed("A")])
        state.chooseApps(include: [], exclude: [installed("A")])

        #expect(state.grid.removedBundleIDs.contains("com.test.A"))
        #expect(!AppDelegate.shouldConfirmReplacingLayout(state))
    }
}

@MainActor @Suite(.tempDir) struct LoadProblemTests {
    func load(_ contents: String) throws -> AppState {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data(contents.utf8).write(to: url)
        return AppState(prefs: testPreferences(), store: GridStore(url: url))
    }

    @Test func newerFormatIsKeptAndExplained() throws {
        let state = try load(#"{"version": 99, "pages": []}"#)
        let problem = try #require(state.loadProblem)
        #expect(problem.backup.lastPathComponent.hasPrefix("grid.newer-"))
        #expect(FileManager.default.fileExists(atPath: problem.backup.path))
        #expect(!state.hasGridFile)
    }

    @Test func sizeChosenBeforeTheFirstLayoutIsSaved() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let state = AppState(prefs: testPreferences(), store: store)
        state.resize(rows: 6, columns: 9)
        #expect(state.saveNow())
        let again = AppState(prefs: testPreferences(), store: store)
        #expect(again.grid.rows == 6 && again.grid.columns == 9)
        #expect(!again.hasGridFile, "the welcome window still comes up")
    }

    @Test func corruptFileIsSetAside() throws {
        let state = try load("not json")
        #expect(state.loadProblem?.backup.lastPathComponent.hasPrefix("grid.corrupt-") == true)
    }

    @Test func partlyReadableBackupIsNotSilentlyRestored() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try Data("not json".utf8).write(to: store.url)
        let backup = #"{"pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}, {"type": "app", "app": {"name": "Missing path"}}]}]}"#
        try Data(backup.utf8).write(to: store.backupURL)

        let state = AppState(prefs: testPreferences(), store: store)
        #expect(!state.hasGridFile)
        #expect(state.recoveryNotice == nil)
        #expect(state.loadProblem?.message.contains("previous-save backup") == true)
        // Set aside where the message says, so the next saves' backups can't replace it.
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(files.first { $0.hasPrefix("grid.partial-backup-") })
        #expect(state.loadProblem?.message.contains(aside) == true)
        let kept = dir.appendingPathComponent(aside)
        #expect(try String(contentsOf: kept, encoding: .utf8) == backup)

        state.apply { $0.appendAtEnd([.app(AppRef(bundleID: "b", path: "/Applications/B.app", name: "B"))]) }
        #expect(state.saveNow())
        state.apply { $0.appendAtEnd([.app(AppRef(bundleID: "c", path: "/Applications/C.app", name: "C"))]) }
        #expect(state.saveNow())
        #expect(try String(contentsOf: kept, encoding: .utf8) == backup)
    }

    @Test(arguments: [
        #"{"version": 1, "pages": null}"#,
        #"{"version": 1, "pages": [{"items": null}]}"#,
        #"{"version": 1, "pages": [{"items": [{"type": "folder", "folder": {"apps": null}}]}]}"#,
    ])
    func nullLayoutListsRestoreTheBackupInsteadOfStartingAnEmptyLayout(contents: String) throws {
        let first = makeState(["A"])
        #expect(first.saveNow())
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        #expect(first.saveNow())
        try Data(contents.utf8).write(to: first.store.url)

        let recovered = AppState(prefs: testPreferences(), store: first.store)
        #expect(recovered.grid.allApps.map(\.title) == ["A"])
        #expect(recovered.hasGridFile)
        #expect(recovered.recoveryNotice != nil)
        #expect(recovered.saveNow())
        #expect(try recovered.store.load().allApps.map(\.title) == ["A"])
    }

    @Test func aPartlyReadableLayoutIsCopiedAsideAndExplained() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}, {"type": "app", "app": {"name": "Nor this"}}]}], "removedBundleIDs": []}"#
        let state = try load(original)
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.loadProblem == nil)
        let notice = try #require(state.recoveryNotice)
        #expect(notice.message.hasPrefix("2 entries"))
        #expect(notice.file.lastPathComponent.hasPrefix("grid.partial-"))
        #expect(try String(contentsOf: notice.file, encoding: .utf8) == original, "the file as it was")
    }

    @Test func aPartlyReadableLayoutThatCantBeCopiedIsExplainedAtLaunchAndKept() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}, {"type": "app", "app": {"name": "Nor this"}}]}], "removedBundleIDs": []}"#
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data(original.utf8).write(to: url)
        // No copy can be made beside it.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.hasGridFile, "so the welcome window, which tells of load problems, stays shut")
        let notice = try #require(state.recoveryNotice, "told at launch instead")
        #expect(notice.message.hasPrefix("2 entries"))
        #expect(notice.file == url)
        #expect(!state.saveNow(reportingFailure: false), "recovery blocked saves even before an edit")
        #expect(state.lastSaveError?.localizedDescription == notice.message)
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        #expect(!state.saveNow(reportingFailure: false))
        #expect(state.lastSaveError?.localizedDescription == notice.message, "a save says why, not that the file couldn't be read")
        #expect(try String(contentsOf: url, encoding: .utf8) == original)
    }

    @Test func aPartlyReadableLayoutIsWrittenBackSoTheNextLaunchDoesNotAskAgain() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}]}], "removedBundleIDs": []}"#
        let first = try load(original)
        #expect(first.recoveryNotice != nil)
        first.saveNow() // as the save `init` schedules does, unchanged since
        #expect(try GridStore.decodeCountingSkipped(Data(contentsOf: first.store.url)).skipped == 0)
        let next = AppState(prefs: testPreferences(), store: first.store)
        #expect(next.recoveryNotice == nil)
        #expect(next.loadProblem == nil)
        #expect(next.grid.allApps.map(\.title) == ["A"])
    }

    @Test func aJSONObjectWithoutPagesIsNotAnEmptyLayout() throws {
        // As a damaged file or another app's JSON: set aside, never read as an empty grid.
        let state = try load("{}")
        #expect(state.loadProblem?.backup.lastPathComponent.hasPrefix("grid.corrupt-") == true)
        #expect(throws: GridFileError.self) { try GridStore.decode(Data(#"{"rows": 5}"#.utf8)) }
        #expect(try GridStore.decode(Data(#"{"pages": []}"#.utf8)).allApps.isEmpty, "exclusions only")
    }

    @Test func savesKeepThePreviousOneToRestoreFromWhenTheLastIsUnreadable() throws {
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        #expect(try first.store.loadBackup().allApps.map(\.title) == ["A"], "the save before last")

        try Data().write(to: first.store.url) // as a power cut right after writing can leave it
        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.hasGridFile)
        #expect(state.loadProblem == nil)
        let notice = try #require(state.recoveryNotice)
        #expect(notice.file.lastPathComponent.hasPrefix("grid.corrupt-"))
        #expect(FileManager.default.fileExists(atPath: notice.file.path))
    }

    @Test func aSymlinkedLayoutIsRecoveredBesideTheFileItPointsAt() throws {
        // As a dotfiles repository can hold it: the layout lives elsewhere, linked from here.
        let real = TempDir.url.appendingPathComponent("dotfiles/grid.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let link = TempDir.url.appendingPathComponent("grid.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        try Data().write(to: real)

        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.grid.allApps.map(\.title) == ["A"], "restored from the backup beside the real file")
        let notice = try #require(state.recoveryNotice)
        #expect(notice.file.deletingLastPathComponent().lastPathComponent == "dotfiles")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path, "the link stays")
        state.saveNow()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try GridStore(url: real).load().allApps.map(\.title) == ["A"])
    }

    @Test func aLayoutRestoredFromTheBackupIsWrittenBackWithoutWaitingForAChange() async throws {
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        try Data().write(to: first.store.url)

        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.recoveryNotice != nil)
        #expect(!state.store.exists, "the unreadable file was set aside")
        // Not a fixed wait: other tests running alongside keep the main actor busy.
        for _ in 0..<50 where !state.store.exists { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try state.store.load().allApps.map(\.title) == ["A"])
    }

    @Test func theBackupIsRefreshedAtTheFirstSaveOfARunNotAtEveryOne() throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "B") }
        state.saveNow()
        state.apply { $0.rename(a.id, to: "C") }
        state.saveNow()
        #expect(try state.store.loadBackup().allApps.map(\.title) == ["A"], "kept: refreshed less often")
        let next = AppState(prefs: testPreferences(), store: state.store)
        next.apply { $0.rename(a.id, to: "D") }
        next.saveNow()
        #expect(try next.store.loadBackup().allApps.map(\.title) == ["C"], "a new run refreshes it at once")
    }

    @Test func theBackupIsRefreshedAgainOnceTheIntervalHasPassed() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let writer = LayoutWriter(store: GridStore(url: TempDir.url.appendingPathComponent("grid.json"))) {
            clock.withLock { $0 }
        }
        func save(_ name: String) throws {
            if let error = writer.save(Grid(pages: [Page(items: [.app(AppRef(bundleID: nil, path: "/Applications/\(name).app", name: name))])])).error {
                throw error
            }
        }
        func backup() throws -> [String] { try writer.store.loadBackup().allApps.map(\.title) }
        try save("A")
        try save("B") // the first save to refresh it: A
        try save("C")
        clock.withLock { $0 += LayoutWriter.backupInterval - 1 }
        try save("D")
        #expect(try backup() == ["A"], "kept until the interval has passed")
        clock.withLock { $0 += 1 }
        try save("E")
        #expect(try backup() == ["D"], "then refreshed with the save before")
        try save("F")
        #expect(try backup() == ["D"])
    }
}
