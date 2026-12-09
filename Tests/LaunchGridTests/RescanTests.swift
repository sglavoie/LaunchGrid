import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@Suite struct LaunchFallbackTests {
    let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
    let beta = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Volumes/Ext/Xcode-beta.app", name: "Xcode-beta")

    func grid(_ apps: AppRef...) -> Grid {
        Grid(rows: 5, columns: 7, pages: [Page(items: apps.map(GridItem.app))])
    }

    @Test func aMovedAppIsFollowed() {
        let moved = AppRef(bundleID: "com.test.A", path: "/Applications/A.app", name: "A")
        #expect(AppState.followsLaunch(to: "/Users/x/Applications/A.app", of: moved, in: grid(moved, xcode),
                                       isReachable: { _ in true }, pathExists: { _ in false }))
    }

    @Test func aTileDoesNotTakeOverAnotherTilesCopy() {
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(xcode, beta),
                                        isReachable: { _ in true }, pathExists: { _ in false }),
                "a copy already represented by another tile must not take over this tile")
    }

    @Test func aMissingTileDoesNotLaunchAnotherCopy() {
        #expect(Launcher.shouldRejectFallback(xcode.path, from: beta.path,
                                              knownPaths: [xcode.path], otherTilePaths: [xcode.path]))
        #expect(Launcher.shouldRejectFallback(xcode.path, from: beta.path),
                "a different bundle filename may be another copy even when it has no tile")
        #expect(!Launcher.shouldRejectFallback("/Users/x/Applications/Xcode-beta.app", from: beta.path),
                "moving the same bundle to another folder still permits the fallback")
        #expect(Launcher.shouldRejectFallback("/Users/x/Applications/Xcode-beta.app", from: beta.path,
                                              otherTilePaths: ["/Users/x/Applications/Xcode-beta.app"]))
    }

    @Test func aMissingTileDoesNotLaunchAnAlreadyKnownCopyWithTheSameName() {
        let original = "/Applications/Editor.app"
        let existingCopy = "/Users/x/Applications/Editor.app"
        #expect(Launcher.shouldRejectFallback(existingCopy, from: original,
                                              knownPaths: [original, existingCopy]))
        #expect(!Launcher.shouldRejectFallback(existingCopy, from: original,
                                               knownPaths: [original]),
                "a copy first seen after the old path disappeared can be a move")
    }

    @Test func anExcludedCopyIsNeverALaunchFallback() {
        let original = "/Applications/Editor.app"
        let excluded = "/Users/x/Applications/Editor.app"
        #expect(Launcher.shouldRejectFallback(excluded, from: original, excludedPaths: [excluded]))
        let external = "/Volumes/Apps/Editor.app"
        #expect(Launcher.shouldRejectFallback(external, from: original,
                                              knownPaths: [external], excludedPaths: [external]))
    }

    @Test(.tempDir) func anAliasOfAnotherTileIsNotALaunchFallback() throws {
        let target = TempDir.url.appendingPathComponent("Elsewhere/Editor.app")
        let alias = TempDir.url.appendingPathComponent("Applications/Editor.app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        #expect(Launcher.shouldRejectFallback(target.path, from: "/Old/Editor.app", otherTilePaths: [alias.path]))
    }

    @Test func anUnreachableOrStillPresentAppIsNotRewritten() {
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(beta),
                                        isReachable: { !$0.hasPrefix("/Volumes/Ext/") }, pathExists: { _ in false }))
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(beta),
                                        isReachable: { _ in true }, pathExists: { _ in true }))
    }

    @Test func onlyPathsOnAnUnmountedVolumeAreUnmounted() {
        let name = "LaunchGridTest-\(UUID().uuidString)"
        #expect(Volume.unmountedVolume(for: "/Volumes/\(name)/Xcode-beta.app") == name)
        #expect(Volume.unmountedVolume(for: "/Applications/Xcode.app") == nil)
        #expect(Volume.unmountedVolume(for: "/Volumes") == nil)
    }

    @MainActor @Test func onlyOneCopyHoldsTheInstanceLock() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AppDelegate.acquireInstanceLock(in: folder) == .acquired)
        #expect(AppDelegate.acquireInstanceLock(in: folder) == .held, "a second copy starting meanwhile hands over")
    }

    @MainActor @Test func anUnwritableLayoutFolderStillHasASingleOwner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blockedFolder = dir.appendingPathComponent("not-a-folder")
        try Data("file".utf8).write(to: blockedFolder)
        #expect(AppDelegate.acquireInstanceLock(in: blockedFolder, fallbackDirectory: dir) == .acquired)
        #expect(AppDelegate.acquireInstanceLock(in: blockedFolder, fallbackDirectory: dir) == .held)
    }

    @MainActor @Test func aFailedFallbackLockDoesNotClaimSuccess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blockedFallback = dir.appendingPathComponent("not-a-folder")
        try Data("file".utf8).write(to: blockedFallback)
        let result = AppDelegate.acquireInstanceLock(in: dir, fallbackDirectory: blockedFallback)
        if case .unavailable = result {} else { Issue.record("lock failure was reported as \(result)") }
    }

    @Test func theMountedVolumesComeFromTheSystem() throws {
        let names = try #require(Volume.mountedNames())
        let urls = try #require(FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: []))
        let mounted = Set(urls.map { ($0.path as NSString).pathComponents }
            .filter { $0.count == 3 && $0[1] == "Volumes" }.map { $0[2] })
        #expect(names.isSuperset(of: mounted))
        let startup = try #require(try URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName)
        #expect(names.contains(startup), "the startup disk, linked to / from there")
    }

    @Test func aLeftoverMountPointDoesNotCountAsAMountedVolume() throws {
        let urls = [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes/Online")]
        let names = try #require(Volume.mountedNames(from: urls) { _ in "Startup" })
        #expect(names == ["Startup", "Online"])
        #expect(Volume.unmountedVolume(for: "/Volumes/Leftover/App.app", mounted: names) == "Leftover")
        #expect(Volume.unmountedVolume(for: "/Volumes/Online/App.app", mounted: names) == nil)
        #expect(!AppState.isReachable("/Volumes/Leftover/App.app", unreachableFolders: [], mountedVolumes: names))
        #expect(Volume.mountedNames(from: nil) { _ in "Startup" } == nil)
    }
}

@Suite struct LayoutExclusionTests {
    @Test(arguments: [false, true])
    func loadingOneCopyKeepsOtherCopiesExcluded(exclusionInFile: Bool) {
        let stable = InstalledApp(bundleID: "com.test.editor", path: "/Applications/Editor.app", name: "Editor")
        let beta = InstalledApp(bundleID: stable.bundleID, path: "/Applications/Editor-beta.app", name: "Editor Beta")
        let file = Grid(pages: [Page(items: [.app(stable.makeRef())])],
                        removedBundleIDs: exclusionInFile ? [stable.key] : [])
        var merged = AppState.keepingExclusions(exclusionInFile ? [] : [stable.key], in: file, installed: [stable, beta])
        #expect(!merged.isExcluded(stable))
        #expect(merged.isExcluded(beta))
        _ = Reconciler.reconcile(&merged, installed: [stable, beta], autoAdd: true)
        #expect(merged.allApps.map(\.path) == [stable.path])

        // A layout explicitly containing both copies includes both, regardless of their order.
        var both = file
        both.pages[0].items.insert(.app(beta.makeRef()), at: 0)
        let included = AppState.keepingExclusions([stable.key], in: both, installed: [stable, beta])
        #expect(included.removedBundleIDs.isEmpty)
    }

    @Test func loadingALayoutKeepsCurrentExclusionsUnlessItHasThoseApps() {
        let a = AppRef(bundleID: "com.test.A", path: "/Applications/A.app", name: "A")
        let c = AppRef(bundleID: "com.test.C", path: "/Applications/C.app", name: "C")
        var file = Grid(rows: 5, columns: 7, pages: [Page(items: [.app(a), .app(c)])])
        file.removedBundleIDs = ["com.test.D"]
        let current: Set<String> = ["com.test.B", "/Applications/Xcode-beta.app", "com.test.C"]
        let merged = AppState.keepingExclusions(current, in: file)
        #expect(merged.removedBundleIDs == ["com.test.B", "/Applications/Xcode-beta.app", "com.test.D"])
        #expect(merged.allApps.map(\.name) == ["A", "C"])
    }
}

@Suite struct IconStaleTests {
    @Test func theGenericIconOfAMissingAppIsReplacedOnceItAppears() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = IconProvider()
        _ = await icons.icon(app.path)
        #expect(icons.cached(app.path) != nil)
        #expect(icons.dropStale([app.path]).isEmpty, "still missing")

        let plist = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict/></plist>".utf8).write(to: plist)
        #expect(icons.dropStale([app.path]) == [app.path])
        await icons.renderAll([app.path])
        #expect(icons.cached(app.path) != nil)
    }
}

@MainActor @Suite(.tempDir) struct RescanTests {
    @MainActor final class Log {
        var entries: [String] = []
    }

    @Test(.timeLimit(.minutes(1))) func completionsQueuedDuringAScanRunAfterTheScanThatServesThem() async throws {
        let state = makeState()
        let scans = OSAllocatedUnfairLock(initialState: 0)
        state.scanner = { _ in
            let n = scans.withLock { $0 += 1; return $0 }
            Thread.sleep(forTimeInterval: 0.1)
            return AppScanner.ScanResult(apps: n == 1 ? [installed("A")] : [installed("A"), installed("B")])
        }
        let log = Log()
        state.rescan { log.entries.append("first saw \(state.installed.count)") }
        state.rescan { log.entries.append("second saw \(state.installed.count)") }
        state.rescan { log.entries.append("third saw \(state.installed.count)") }
        // Other suites share the main actor. Wait for completion, with the test's time
        // limit bounding a genuine hang, instead of charging their work to a short deadline.
        while log.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.entries == ["first saw 1", "second saw 2", "third saw 2"])
        #expect(scans.withLock { $0 } == 2, "requests during a scan share one more")
    }
}

@MainActor @Suite(.tempDir) struct HungScanTests {
    @Test(.timeLimit(.minutes(1))) func whatWaitsForAScanThatHangsGoesAheadAndTheScanStillCounts() async throws {
        let state = makeState()
        state.scanTimeout = .milliseconds(200)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() } // cancellation must also release the background worker
        state.scanner = { _ in
            let n = scans.withLock { $0 += 1; return $0 }
            // The first hangs, as a read of a volume that stopped answering does, until released.
            if n == 1 { release.wait() }
            return AppScanner.ScanResult(apps: n == 1 ? [installed("A")] : [installed("A"), installed("B")])
        }
        let log = RescanTests.Log()
        state.rescan { log.entries.append("launch saw \(state.installed.count)") }
        state.rescan { log.entries.append("queued saw \(state.installed.count)") }
        state.rescan()
        while log.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.entries == ["launch saw 0", "queued saw 0"], "they went ahead without it")
        // The watchdog can run before a busy background queue even starts the scan.
        while scans.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(scans.withLock { $0 } == 1, "no second scan stuck behind the same read")
        state.rescan { log.entries.append("later saw \(state.installed.count)") }
        #expect(log.entries.last == "later saw 0", "one asked for now doesn't wait either")

        // It ends after all: taken in, its waiters not run twice, and the queued scan follows.
        release.signal()
        while state.installed.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.installed.map(\.name) == ["A", "B"])
        #expect(scans.withLock { $0 } == 2)
        #expect(log.entries.count == 3)
    }
}

@MainActor @Suite(.tempDir) struct ReplaceGridTests {
    @Test(arguments: [false, true])
    func loadingALayoutDropsSelectionsInsideTheFolderItCloses(unchanged: Bool) {
        let state = makeState()
        let app = installed("A").makeRef()
        let folder = Folder(name: "Work", apps: [app])
        let other = installed("B").makeRef()
        let layout = Grid(pages: [Page(items: [.folder(folder), .app(other)])])
        state.replaceGrid(layout)
        state.openFolder(folder.id)
        state.selection = [app.id, other.id]

        var replacement = layout
        if !unchanged { replacement.pages[0].title = "Imported" }
        state.replaceGrid(replacement)

        #expect(state.openFolderID == nil)
        #expect(!state.selection.contains(app.id))
        state.remove(state.orderedSelection)
        #expect(state.grid.item(app.id) != nil)
    }

    @Test(arguments: [false, true])
    func replacingALayoutClearsFocusFromTheFolderItCloses(unchanged: Bool) {
        let state = makeState()
        let folder = Folder(name: "Work", apps: ["A", "B", "C"].map { installed($0).makeRef() })
        let layout = Grid(pages: [Page(items: [.folder(folder)])])
        state.replaceGrid(layout)
        state.openFolder(folder.id)
        state.focusIndex = 2

        var replacement = layout
        if !unchanged { replacement.pages[0].title = "Imported" }
        state.replaceGrid(replacement)

        #expect(state.openFolderID == nil)
        #expect(state.focusIndex == nil, "a closed folder's app index is not a top-level item index")
    }

    @Test func restartingWithOnlyPrunedAppsRestoresTheExistingLayout() throws {
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "My App") }
        let pageID = state.grid.pages[0].id
        state.catalogScanned([installed("B")])
        #expect(state.grid.allApps.isEmpty)
        #expect(state.grid.recentlyPruned.count == 1)
        #expect(state.saveNow())

        let reopened = AppState(prefs: state.prefs, store: state.store)
        #expect(reopened.hasGridFile, "a temporarily empty layout is not a first launch")
        reopened.catalogScanned([installed("A"), installed("B")])
        #expect(reopened.grid.allApps.map(\.id) == [a.id])
        #expect(reopened.grid.allApps.map(\.title) == ["My App"])
        #expect(reopened.grid.pages[0].id == pageID)
    }

    @Test func replacingAnEmptyGridDropsItsRedoHistory() {
        let state = makeState()
        state.newPage()
        state.undo()
        #expect(state.canRedo)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(installed("A").makeRef())])]))
        #expect(!state.canRedo)
        state.redo()
        #expect(state.grid.allApps.map(\.name) == ["A"], "redo must not bring back the empty grid")
    }
}

@MainActor @Suite(.tempDir) struct FocusContinuityTests {
    @Test func aRescanKeepsFocusOnTheSameApp() throws {
        let state = makeState(["A", "B", "C"])
        state.prefs.autoAddApps = false
        state.focusIndex = 1
        let focused = state.grid.allApps[1].id
        state.catalogScanned([installed("B"), installed("C")],
                             outside: AppState.OutsideRead(checked: [installed("A").path]),
                             disk: DiskState(mountedVolumes: []))
        #expect(state.currentItems.map(\.title) == ["B", "C"])
        let index = try #require(state.focusIndex)
        #expect(state.currentItems[index].id == focused)
    }

    @Test func sortingAndUndoKeepFocusOnTheSameApp() throws {
        let state = makeState(["C", "A", "B"])
        let focused = state.grid.allApps[0].id
        state.focusIndex = 0
        state.sortCurrentPage()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
        state.undo()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
        state.redo()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
    }

    @Test func removingAnEarlierSearchResultKeepsTheFocusedResult() throws {
        let state = makeState(["App A", "App B", "App C"])
        let focused = state.grid.allApps[1].id
        state.query = "App"
        state.focusIndex = 1
        state.remove([state.grid.allApps[0].id])
        #expect(state.searchResults[try #require(state.focusIndex)].id == focused)
    }

    @Test func removingAnEarlierFolderAppKeepsFocusVisibleAcrossPages() throws {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])]))
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 28
        state.remove([refs[0].id])
        #expect(state.openFolder?.apps[try #require(state.focusIndex)].id == refs[28].id)
        #expect(state.folderPage == 0, "the focused app moved to the previous folder page")
    }

    @Test func removingTheFocusedAppFocusesItsSuccessor() throws {
        let state = makeState(["A", "B", "C"])
        state.focusIndex = 1
        state.remove([state.grid.allApps[1].id])
        #expect(state.currentItems[try #require(state.focusIndex)].title == "C")
    }
}

@MainActor @Suite(.tempDir) struct FolderPageTests {
    @Test func anOpenFolderFollowsItsPageWhenAnInsertionSpillsIt() throws {
        let state = makeState()
        let folder = Folder(name: "F", apps: [installed("A").makeRef()])
        state.replaceGrid(Grid(rows: 1, columns: 2, pages: [
            Page(items: [.app(installed("B").makeRef()), .folder(folder)]),
            Page(items: [.app(installed("C").makeRef())]),
        ]))
        state.openFolder(folder.id)
        // Restoring a temporarily missing app can insert ahead of the open folder.
        state.apply { $0.insert([.app(installed("Returning").makeRef())], page: 0, at: 0) }
        let location = try #require(state.grid.locate(folder.id))
        #expect(location.page == 1)
        #expect(state.currentPage == location.page, "the folder stays over the page containing its icon")
        state.closeFolder(restoringFocus: true)
        let focus = try #require(state.focusIndex)
        #expect(state.currentItems[safe: focus]?.id == folder.id)
    }

    @Test(arguments: [2, 5])
    func resizingKeepsTheFocusedFolderAppVisible(rows: Int) {
        let state = makeState()
        let refs = (1...20).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 3, columns: 2, pages: [Page(items: [.folder(folder)])]))
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 5

        state.resize(rows: rows, columns: 2)
        #expect(state.focusIndex == 5)
        #expect(state.folderPage == 5 / FolderLayout.perPage(state.grid))
        state.undo()
        #expect(state.folderPage == 1)
        state.redo()
        #expect(state.folderPage == 5 / FolderLayout.perPage(state.grid))
    }

    @Test func removingTheLastPagesOnlyAppMovesBackAPage() {
        let state = makeState()
        let refs = (1...29).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 28
        state.remove([refs[28].id])
        #expect(state.openFolderID == folder.id)
        #expect(state.folderPage == 0)
        #expect(state.focusIndex == 27)
    }

    @Test func turningAFolderPageKeepsFocusOnTheShownPage() {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.openFolder(folder.id)
        state.focusIndex = 1
        state.flipPage(1)
        #expect(state.folderPage == 1)
        #expect(state.focusIndex == 29, "the same slot on page 2")
        state.focusIndex = 28
        state.flipPage(-1)
        #expect(state.focusIndex == 0)
        state.focusIndex = 5
        state.flipPage(1)
        #expect(state.focusIndex == 29, "clamped to the last app when the slot is empty")
    }
}
