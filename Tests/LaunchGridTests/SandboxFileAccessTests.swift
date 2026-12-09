import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// The sandbox's bookmarks, played out of the sandbox: a bookmark is the path it was made
/// for, and resolves to wherever `moves` says that item is now.
@MainActor final class FakeSandbox {
    var moves: [String: String] = [:]
    var gone: Set<String> = []
    var cannotOpenBookmarks: Set<String> = []
    var cannotBookmark: Set<String> = []
    private(set) var closed: [String] = []
    /// Bookmarks resolved and started, by the path each was made for.
    private(set) var opened: [String] = []

    func install() {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        FileAccess.backend = FileAccess.Backend(
            isActive: { true },
            defaults: { defaults },
            bookmark: { [self] url in cannotBookmark.contains(url.path) ? nil : Data(url.path.utf8) },
            open: { [self] data in
                let path = String(decoding: data, as: UTF8.self)
                opened.append(path)
                guard !cannotOpenBookmarks.contains(path) else { return nil }
                let now = moves[path] ?? path
                guard !gone.contains(now) else { return nil }
                return (URL(fileURLWithPath: now), now != path)
            },
            close: { [self] in closed.append($0.path) }
        )
    }

    var saved: [String: Data] {
        FileAccess.backend.defaults().dictionary(forKey: "bookmarks") as? [String: Data] ?? [:]
    }
}

// Serialized: `FileAccess` is one for the whole process.
@MainActor @Suite(.tempDir, .serialized) struct SandboxFileAccessTests {
    let sandbox = FakeSandbox()

    @Test func aFailedImagePickKeepsTheWorkingImage() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = URL(fileURLWithPath: "/Users/x/old.jpg")
        let new = URL(fileURLWithPath: "/Users/x/new.jpg")
        #expect(PickedFileAccess.replaceImage(with: old, prefs: prefs))

        sandbox.cannotBookmark.insert(new.path)
        #expect(!PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == old.path)
        #expect(FileAccess.isGranted(old.path))
        #expect(sandbox.saved[old.path] != nil && sandbox.saved[new.path] == nil)

        sandbox.cannotBookmark.remove(new.path)
        sandbox.gone.insert(new.path)
        #expect(!PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == old.path)
        #expect(FileAccess.isGranted(old.path))
        #expect(sandbox.saved[new.path] == nil, "an unselected pending bookmark is not kept")

        sandbox.gone.remove(new.path)
        #expect(PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == new.path)
        #expect(!FileAccess.isGranted(old.path) && sandbox.saved[old.path] == nil)
    }

    @Test func picksWithoutABookmarkAreNotAddedButPendingBookmarksCanRetry() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let failedFolder = URL(fileURLWithPath: "/Users/x/NoAccess")
        let pendingFolder = URL(fileURLWithPath: "/Users/x/Pending")
        sandbox.cannotBookmark.insert(failedFolder.path)
        #expect(!PickedFileAccess.addFolder(failedFolder, prefs: prefs))
        #expect(prefs.extraFolders.isEmpty)
        sandbox.gone.insert(pendingFolder.path)
        #expect(PickedFileAccess.addFolder(pendingFolder, prefs: prefs))
        #expect(prefs.extraFolders == [pendingFolder.path])
        #expect(sandbox.saved[pendingFolder.path] != nil)

        let failedApp = InstalledApp(bundleID: "com.test.Failed", path: "/Users/x/Failed.app", name: "Failed")
        let pendingApp = InstalledApp(bundleID: "com.test.Pending", path: "/Users/x/Pending.app", name: "Pending")
        let scannedApp = InstalledApp(bundleID: "com.test.Scanned", path: "/Applications/Scanned.app", name: "Scanned")
        sandbox.cannotBookmark.insert(failedApp.path)
        sandbox.cannotBookmark.insert(scannedApp.path)
        sandbox.gone.insert(pendingApp.path)
        #expect(PickedFileAccess.appsWithLastingAccess([failedApp, pendingApp]) == [pendingApp])
        #expect(PickedFileAccess.appsWithLastingAccess([scannedApp], scannedPaths: [scannedApp.path]) == [scannedApp])
        #expect(sandbox.saved[failedApp.path] == nil && sandbox.saved[pendingApp.path] != nil)
    }

    @Test func failedAppBookmarkReopenKeepsTileAndRetriesAfterAccessReturns() async throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let path = TempDir.url.appendingPathComponent("Elsewhere/B.app").path
        #expect(FileAccess.remember(URL(fileURLWithPath: path)))
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        var grid = state.grid
        grid.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: path, name: "B")))
        state.replaceGrid(grid)

        let missing = AppState.OutsideRead(checked: [path])
        state.catalogScanned([installed("A")], outside: missing, reopened: [:])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        #expect(FileAccess.unresolvedAppPaths.contains(path))
        #expect(sandbox.saved[path] != nil)
        state.catalogScanned([installed("A"), installed("B")], outside: missing, reopened: [:])
        #expect(state.grid.allApps.map(\.path) == [installed("A").path, path],
                "an unresolved tile must not become another copy with the same bundle ID")
        #expect(state.missingApps.contains(installed("B")),
                "the other copy must remain available in Add Missing Apps")

        // A later scan must offer the saved bookmark for another attempt, even though
        // the earlier attempt released its active access.
        var backend = FileAccess.backend
        backend.openOffMain = { data in
            FileAccess.Opened(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), stale: false)
        }
        FileAccess.backend = backend
        #expect(FileAccess.bookmarksInUse?.bookmarks[path] != nil)

        let app = URL(fileURLWithPath: path)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.B"])
            .write(to: contents.appendingPathComponent("Info.plist"))
        // The scan's disk read preceded the successful bookmark reopen; the app must
        // stay while it is checked again with access restored.
        state.catalogScanned([installed("A"), installed("B")], outside: missing,
                             reopened: [path: FileAccess.Opened(url: app, stale: false)])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        for _ in 0..<50 where !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        #expect(!FileAccess.unresolvedAppPaths.contains(path))
    }

    @Test func failedBookmarkReopenIsRetriedWithoutABackgroundResolver() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let path = "/Users/x/Downloads/A.app"
        #expect(FileAccess.remember(URL(fileURLWithPath: path)))
        sandbox.gone.insert(path)
        #expect(FileAccess.followVanished([path], prefs: prefs).isEmpty)
        #expect(FileAccess.unresolvedAppPaths.contains(path))

        sandbox.gone.remove(path)
        #expect(FileAccess.followVanished([path], prefs: prefs).isEmpty)
        #expect(FileAccess.isGranted(path))
        #expect(!FileAccess.unresolvedAppPaths.contains(path))
    }

    @Test func anAppPickedByPathIsUsedThroughItsBookmark() {
        // Browse hands over a URL made from a path, whose own access can't be started.
        sandbox.install()
        defer { FileAccess.reset() }
        #expect(FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app")))
        #expect(FileAccess.isGranted("/Users/x/Downloads/A.app"))
        #expect(sandbox.opened == ["/Users/x/Downloads/A.app"], "access through the bookmark, not the plain URL")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Downloads/A.app"])
    }

    @Test func aBookmarkThatCannotBeOpenedIsReportedAndRetried() {
        sandbox.install()
        defer { FileAccess.reset() }
        let path = "/Users/x/Downloads/A.app"
        sandbox.gone.insert(path)
        var warned: [String] = []
        let previous = FileAccess.onBookmarkFailure
        FileAccess.onBookmarkFailure = { warned.append($0.path) }
        defer { FileAccess.onBookmarkFailure = previous }

        #expect(!FileAccess.remember(URL(fileURLWithPath: path)))
        #expect(warned == [path])
        #expect(!FileAccess.isGranted(path))
        #expect(sandbox.saved[path] != nil, "the bookmark can be retried")
        sandbox.gone.remove(path)
        #expect(FileAccess.restore(prefs: testPreferences()).isEmpty)
        #expect(FileAccess.isGranted(path))
    }

    @Test func anItemMovedSinceItWasPickedIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.extraFolders = ["/Users/x/Tools"]
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.reset()
        sandbox.install() // a later launch
        sandbox.moves["/Users/x/Tools"] = "/Users/x/Utilities"
        #expect(FileAccess.restore(prefs: prefs) == ["/Users/x/Tools": "/Users/x/Utilities"])
        #expect(FileAccess.isGranted("/Users/x/Utilities") && !FileAccess.isGranted("/Users/x/Tools"))
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Utilities"], "filed under its new path")
        #expect(prefs.extraFolders == ["/Users/x/Utilities"])
    }

    @Test func aScanFolderFollowedWhileFollowingAnAppIsWatchedAgain() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        // The folder's bookmark didn't open at launch, so it is still pending.
        sandbox.gone.insert("/Users/x/Tools")
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: "/Users/x/Tools"), prefs: prefs))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/A.app"))
        let state = AppState(prefs: prefs, store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [
            .app(AppRef(bundleID: "com.test.A", path: "/Users/x/A.app", name: "A"))])]))
        var moved = 0
        state.onScanFoldersMoved = { moved += 1 }

        sandbox.gone.remove("/Users/x/Tools")
        sandbox.moves["/Users/x/Tools"] = "/Users/x/Utilities"
        state.rememberPath("/Users/x/Apps/A.app", of: state.grid.allApps[0].id) // as a launch finding it elsewhere does
        #expect(prefs.extraFolders == ["/Users/x/Utilities"])
        #expect(moved == 1, "the watcher and the scan move with the folder")

        state.rememberPath("/Users/x/Apps2/A.app", of: state.grid.allApps[0].id)
        #expect(moved == 1, "not when no folder moved")
    }

    @Test func anItemInTheTrashIsNotFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.customImagePath = "/Users/x/bg.jpg"
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/bg.jpg"))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves["/Users/x/bg.jpg"] = "/Users/x/.Trash/bg.jpg"
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(prefs.customImagePath == "/Users/x/bg.jpg")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/bg.jpg"])
    }

    @Test(arguments: [false, true])
    func bookmarksMovingIntoEachOthersOldPathsKeepTheirAccess(swapping: Bool) {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let a = "/Users/x/A.app", b = "/Users/x/B.app", c = "/Users/x/C.app"
        for path in [a, b] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.reset()
        sandbox.install() // Both apps moved while LaunchGrid was closed.
        let moves = [a: b, b: swapping ? a : c]
        sandbox.moves = moves

        #expect(FileAccess.restore(prefs: prefs) == moves)
        #expect(Set(sandbox.saved.keys) == Set(moves.values))
        for path in moves.values { #expect(FileAccess.isGranted(path)) }

        // The refreshed bookmarks must also work on the next launch.
        FileAccess.reset()
        sandbox.moves = [:]
        sandbox.install()
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        for path in moves.values { #expect(FileAccess.isGranted(path)) }
    }

    @Test func settingsFollowEachBookmarkMoveOnlyOnce() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let a = "/Users/x/Tools", b = "/Users/x/Utilities"
        prefs.extraFolders = [a, b]
        for path in [a, b] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.reset()
        sandbox.install()
        sandbox.moves = [a: b, b: a]

        #expect(FileAccess.restore(prefs: prefs) == sandbox.moves)
        #expect(prefs.extraFolders == [b, a], "each folder follows its own bookmark once")
    }

    @Test func anItemPickedAgainAtItsNewPlaceKeepsOneBookmark() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/A.app"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Apps/A.app"))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves["/Users/x/A.app"] = "/Users/x/Apps/A.app"
        let closedBefore = sandbox.closed.count
        #expect(FileAccess.restore(prefs: prefs) == ["/Users/x/A.app": "/Users/x/Apps/A.app"])
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app"])
        #expect(sandbox.closed.dropFirst(closedBefore) == ["/Users/x/Apps/A.app"], "one access for it, not two")
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
    }

    @Test func movedItemReplacesAnUnopenableBookmarkAtItsNewPlace() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = "/Users/x/A.app", new = "/Users/x/Apps/A.app"
        FileAccess.remember(URL(fileURLWithPath: old))
        FileAccess.remember(URL(fileURLWithPath: new))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves[old] = new
        sandbox.cannotOpenBookmarks.insert(new)

        #expect(FileAccess.restore(prefs: prefs) == [old: new])
        #expect(FileAccess.isGranted(new), "the moved item's working bookmark still grants access")
        #expect(sandbox.saved.keys.sorted() == [new])

        FileAccess.reset()
        sandbox.cannotOpenBookmarks.remove(new)
        sandbox.moves = [:]
        sandbox.install()
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(FileAccess.isGranted(new), "the replacement bookmark survives relaunch")
    }

    @Test func anAppMovedWhileInUseIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app"))
        sandbox.moves["/Users/x/Downloads/A.app"] = "/Users/x/Apps/A.app"
        #expect(FileAccess.followVanished(["/Users/x/Downloads/A.app", "/Applications/B.app"], prefs: prefs)
            == ["/Users/x/Downloads/A.app": "/Users/x/Apps/A.app"])
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app"])
    }

    @Test func anAppMovedWhileInUseIsFollowedThroughABookmarkAScanResolved() throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/C.app"))
        // As a scan resolves them off the main thread: A moved; C, resolved too, is still there.
        let reopened = ["/Users/x/Downloads/A.app": FileAccess.Opened(url: URL(fileURLWithPath: "/Users/x/Apps/A.app"), stale: true),
                        "/Users/x/Downloads/C.app": FileAccess.Opened(url: URL(fileURLWithPath: "/Users/x/Downloads/C.app"), stale: false)]
        let opened = sandbox.opened.count
        #expect(FileAccess.followVanished(["/Users/x/Downloads/A.app"], prefs: prefs, reopened: reopened)
            == ["/Users/x/Downloads/A.app": "/Users/x/Apps/A.app"])
        #expect(sandbox.opened.count == opened, "nothing resolved again on the main thread")
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
        #expect(FileAccess.isGranted("/Users/x/Downloads/C.app"), "its own access kept")
        #expect(sandbox.closed.filter { $0 == "/Users/x/Downloads/C.app" }.count == 1, "the second access to it ended")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app", "/Users/x/Downloads/C.app"])
    }

    @Test func aStaleBookmarkIsRemadeAndAnUnreachableOneKept() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        FileAccess.reset()
        sandbox.install()
        sandbox.gone = ["/Volumes/Ext/Apps"] // unmounted
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(!FileAccess.isGranted("/Volumes/Ext/Apps"))
        #expect(sandbox.saved.keys.sorted() == ["/Volumes/Ext/Apps"], "kept for when it mounts")
        sandbox.gone = []
        FileAccess.restore(prefs: prefs)
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps"))
    }

    @Test func aFolderOnADriveThatComesBackUnderAnotherNameIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.extraFolders = ["/Volumes/Ext/Apps"]
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps"))
        // Unplugged: the access lapsed with the volume.
        FileAccess.releaseUnmounted(mounted: ["Macintosh HD"])
        #expect(!FileAccess.isGranted("/Volumes/Ext/Apps"))
        #expect(sandbox.closed == ["/Volumes/Ext/Apps"])
        // Plugged back in, mounted as "Ext 1" since a stale "Ext" was still there.
        sandbox.moves["/Volumes/Ext/Apps"] = "/Volumes/Ext 1/Apps"
        #expect(FileAccess.restore(prefs: prefs) == ["/Volumes/Ext/Apps": "/Volumes/Ext 1/Apps"])
        #expect(FileAccess.isGranted("/Volumes/Ext 1/Apps"))
        #expect(prefs.extraFolders == ["/Volumes/Ext 1/Apps"])
    }

    @Test func accessOnMountedVolumesIsKept() {
        sandbox.install()
        defer { FileAccess.reset() }
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.releaseUnmounted(mounted: ["Ext"])
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps") && FileAccess.isGranted("/Users/x/Tools"))
    }

    @Test func appsNoLongerOnTheGridLoseTheirBookmarksAndAccess() {
        sandbox.install()
        defer { FileAccess.reset() }
        for path in ["/Users/x/A.app", "/Users/x/B.app", "/Users/x/Tools"] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.forgetApps(notIn: ["/Users/x/A.app"])
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/A.app", "/Users/x/Tools"])
        #expect(sandbox.closed == ["/Users/x/B.app"])
    }
}
