import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct UndoTests {
    @Test(arguments: [false, true])
    func historyDropsSelectionsMovedIntoAClosedFolder(redo: Bool) {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { _ = $0.group([apps[0].id, apps[1].id], name: "Work") }
        if redo {
            state.undo()
        } else {
            let folder = state.grid.pages[0].items[0].id
            state.apply { $0.ungroup(folder) }
        }
        state.selection = [apps[0].id, apps[2].id]

        if redo { state.redo() } else { state.undo() }

        #expect(state.openFolderID == nil)
        #expect(state.selection == [apps[2].id])
        state.remove(state.orderedSelection)
        #expect(state.grid.item(apps[0].id) != nil)
    }

    @Test(arguments: [false, true])
    func historyPageJumpsDropSelectionsInsideTheFolderTheyClose(redo: Bool) {
        let state = makeState()
        let app = installed("A").makeRef()
        let folder = Folder(name: "Work", apps: [app])
        let other = installed("B").makeRef()
        state.replaceGrid(Grid(pages: [Page(items: [.folder(folder)]), Page(items: [.app(other)])]))
        state.apply { $0.rename(other.id, to: "Renamed") }
        if redo { state.undo() }
        state.openFolder(folder.id)
        state.selection = [app.id, other.id]

        if redo { state.redo() } else { state.undo() }

        #expect(state.currentPage == 1)
        #expect(state.openFolderID == nil)
        #expect(state.selection == [other.id])
        state.remove(state.orderedSelection)
        #expect(state.grid.item(app.id) != nil, "Delete must not remove an app selected inside the closed folder")
    }

    @Test func undoingFolderRemovalRestoresItsTemporarilyMissingApps() {
        let state = makeState()
        state.prefs.autoAddApps = false
        let a = installed("A"), b = installed("B")
        var ref = a.makeRef()
        ref.displayName = "My App"
        let folder = Folder(name: "Work", apps: [ref, b.makeRef()])
        state.replaceGrid(Grid(pages: [Page(items: [.folder(folder)])]))
        state.catalogScanned([b])
        state.remove([folder.id])
        #expect(state.grid.isExcluded(a))
        #expect(state.grid.recentlyPruned.isEmpty)

        state.undo()
        state.catalogScanned([a, b])
        #expect(state.grid.folder(folder.id)?.apps.map(\.title) == ["My App", "B"])
        #expect(state.grid.folder(folder.id)?.apps.first?.id == ref.id)
        #expect(!state.grid.isExcluded(a))
    }

    @Test(arguments: [false, true])
    func pruneMemoryInHistoryKeepsItsBookmark(inRedo: Bool) {
        let state = makeState(["A"])
        let returning = AppRef(bundleID: "com.test.returning", path: "/Users/x/Apps/Returning.app")
        let expired = AppRef(bundleID: "com.test.expired", path: "/Users/x/Apps/Expired.app")
        var remembered = state.grid
        remembered.recentlyPruned = [
            PrunedApp(app: returning, prunedAt: Date(), pageID: remembered.pages[0].id, index: 0),
            PrunedApp(app: expired, prunedAt: Date().addingTimeInterval(-Reconciler.restoreWindow - 60),
                      pageID: remembered.pages[0].id, index: 0),
        ]
        state.replaceGrid(remembered)
        if inRedo {
            state.undo()
        } else {
            state.apply { $0.recentlyPruned = [] }
        }
        #expect(state.grid.recentlyPruned.isEmpty)
        #expect(state.appPathsInUse.contains(returning.path), "history can restore its slot and needs sandbox access")
        #expect(!state.appPathsInUse.contains(expired.path), "expired slots no longer need access")
    }

    @Test func rememberingAMovedAppIsNotAnUndoStep() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.undo()
        #expect(state.canUndo == false)
        #expect(state.canRedo)

        state.rememberPath("/Users/x/Applications/A.app", of: a.id)
        #expect(state.grid.allApps.first?.path == "/Users/x/Applications/A.app")
        #expect(state.canUndo == false)
        #expect(state.canRedo, "redo history survives")
    }

    @Test func undoDoesNotBringBackUninstalledApps() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.catalogScanned([installed("A")]) // B was uninstalled since.
        #expect(state.grid.allApps.map(\.name) == ["A"])

        state.undo()
        #expect(state.grid.allApps.map(\.title) == ["A"])
        state.redo()
        #expect(state.grid.allApps.map(\.title) == ["Renamed"])
    }

    @Test(arguments: [false, true], [false, true])
    func scansKeepRenamedAppsInTheirSlotWhenUndoingAndRedoing(autoAdd: Bool, prunedFirst: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        if prunedFirst { state.catalogScanned([installed("B")]) }
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        state.catalogScanned([renamed, installed("B")])
        // By the next scan, the new path is no longer a newly discovered copy.
        state.catalogScanned([renamed, installed("B")])

        state.undo()
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == renamed.name)
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")
    }

    /// Renamed and then renamed back (or the rename undone in Finder): the tile follows it
    /// both ways, even though a scan once listed its first path.
    @Test(arguments: [false, true])
    func anAppRenamedBackKeepsItsTile(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/Bar.app", name: "Bar")
        state.catalogScanned([renamed, installed("B")])
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])

        state.catalogScanned([installed("A"), installed("B")])
        #expect(state.grid.allApps.map(\.path) == [installed("A").path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
    }

    /// The first scan after a launch knows the copies the last run found: Xcode deleted while
    /// LaunchGrid wasn't running doesn't make its tile Xcode-beta, there all along.
    @Test func aGoneAppDoesNotTakeOverACopyFromTheLastRun() throws {
        let dir = TempDir.url
        let prefs = testPreferences()
        prefs.autoAddApps = false
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool.app", name: "LGTest Tool")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool-beta.app", name: "LGTest Tool-beta")
        let first = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        first.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: xcode.bundleID, path: xcode.path, name: xcode.name))])]))
        first.catalogScanned([xcode, beta])
        #expect(first.grid.allApps.map(\.path) == [xcode.path])
        _ = first.saveNow()

        let next = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        next.catalogScanned([beta])
        #expect(next.grid.allApps.map(\.path) != [beta.path], "Xcode's tile isn't Xcode-beta's")

        // An app renamed while LaunchGrid wasn't running is new, so its tile still follows it.
        let renamed = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool 2.app", name: "LGTest Tool 2")
        let other = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        other.catalogScanned([beta, renamed])
        #expect(other.grid.allApps.map(\.path) == [renamed.path])
    }

    /// A folder the last scan couldn't list still had its apps: the next launch doesn't take
    /// them for new ones, so a deleted app's tile doesn't become a copy that was there all along.
    @Test func aFolderTheLastScanMissedKeepsItsAppsForTheNextLaunch() throws {
        let dir = TempDir.url
        let prefs = testPreferences()
        prefs.autoAddApps = false
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool.app", name: "LGTest Tool")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Users/t/Tools/LGTest Tool-beta.app", name: "LGTest Tool-beta")
        let first = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        first.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: xcode.bundleID, path: xcode.path, name: xcode.name))])]))
        first.catalogScanned([xcode, beta], hasReadableRoot: true)
        first.catalogScanned([xcode], unlisted: ["/Users/t/Tools"], hasReadableRoot: true)
        #expect(prefs.scannedPaths.contains(beta.path))
        _ = first.saveNow()

        let next = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        next.catalogScanned([beta], hasReadableRoot: true)
        #expect(next.grid.allApps.isEmpty, "Xcode's tile isn't Xcode-beta's")
    }

    @Test func pathsToRememberKeepOnlyWhatTheScanCouldNotSee() {
        let previous = ["/Applications/Gone.app", "/Users/t/Tools/Beta.app", "/Volumes/Ext/Apps/X.app"]
        let scanned = ["/Applications/New.app"]
        #expect(AppState.pathsToRemember(scanned: scanned, previous: previous, unseen: ["/Users/t/tools", "/Volumes/Ext/Apps"],
                                         hasReadableRoot: true)
            == ["/Applications/New.app", "/Users/t/Tools/Beta.app", "/Volumes/Ext/Apps/X.app"])
        #expect(AppState.pathsToRemember(scanned: scanned, previous: previous, unseen: [], hasReadableRoot: true) == scanned)
        #expect(AppState.pathsToRemember(scanned: [], previous: previous, unseen: [], hasReadableRoot: false) == previous.sorted())
        // A sibling whose name only starts the same isn't inside the folder.
        #expect(AppState.pathsToRemember(scanned: [], previous: ["/Users/t/Tools2/A.app"], unseen: ["/Users/t/Tools"],
                                         hasReadableRoot: true).isEmpty)
    }

    @Test func historyDoesNotMistakeAnExistingCopyForARename() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/Other A.app", name: "Other A")
        state.catalogScanned([installed("A"), installed("B"), copy])
        state.remove([a.id])
        let outside = AppState.OutsideRead(checked: [a.path])
        state.catalogScanned([installed("B"), copy], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.grid.recentlyPruned.first?.app.id == a.id)
        #expect(state.grid.recentlyPruned.first?.app.path == a.path)
    }

    @Test func anAppStillAtItsHistoricalPathDoesNotFollowAnotherCopy() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        state.catalogScanned([installed("A"), installed("B")])
        state.remove([a.id])
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        let outside = AppState.OutsideRead(apps: [a.path: installed("A")], checked: [a.path], existing: [a.path])
        state.catalogScanned([installed("B"), copy], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.path) == [a.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
    }

    @Test(arguments: [false, true])
    func undoingRemovalKeepsAnAppRenamedWhileItWasExcluded(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.remove([a.id])

        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        let outside = AppState.OutsideRead(checked: [a.path])
        state.catalogScanned([renamed, installed("B")], outside: outside)
        state.catalogScanned([renamed, installed("B")], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")

        state.redo()
        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.grid.isExcluded(renamed))
        state.undo()
        #expect(state.grid.allApps.first?.path == renamed.path)
        #expect(state.grid.allApps.first?.id == a.id)
    }

    @Test func aCopyRenamedWhileRemovedKeepsItsExclusionAndUndoTile() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.apply { $0.rename(tile.id, to: "Beta") }
        state.remove([tile.id])
        let renamed = InstalledApp(bundleID: beta.bundleID, path: "/Applications/New Xcode-beta.app", name: "New Xcode-beta")
        let outside = AppState.OutsideRead(checked: [beta.path])
        state.catalogScanned([original, renamed], outside: outside)
        state.catalogScanned([original, renamed], outside: outside)

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [renamed.path])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == [original.path, renamed.path])
        #expect(state.grid.allApps.last?.id == tile.id)
        #expect(state.grid.allApps.last?.title == "Beta")
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [renamed.path])
    }

    @Test func scanDetectedMovesKeepRedoExclusionsForAppCopies() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])
        state.undo()

        let moved = InstalledApp(bundleID: beta.bundleID, path: "/Applications/Dev/Xcode-beta.app", name: beta.name)
        state.catalogScanned([original, moved])
        state.redo()

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])
    }
}
