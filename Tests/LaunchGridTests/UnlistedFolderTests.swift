import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct UnlistedFolderTests {
    @Test func failedChildMetadataProtectsAppsAndEveryRootAlias() throws {
        let fm = FileManager.default
        let root = TempDir.url.appendingPathComponent("Apps")
        let alias = TempDir.url.appendingPathComponent("Alias")
        let direct = root.appendingPathComponent("Direct.app")
        let nested = root.appendingPathComponent("Locked/Nested.app")
        let target = TempDir.url.appendingPathComponent("Elsewhere/Target.app")
        let linked = root.appendingPathComponent("Linked.app")
        for app in [direct, nested, target] {
            let contents = app.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.\(app.lastPathComponent)"])
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        try fm.createSymbolicLink(at: linked, withDestinationURL: target)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)

        let result = AppScanner.scanReporting(roots: [alias, root], maxDepth: 3) { url, keys in
            if ["Direct.app", "Locked", "Target.app"].contains(url.lastPathComponent) {
                throw CocoaError(.fileReadNoPermission)
            }
            return try url.resourceValues(forKeys: keys)
        }
        #expect(result.hasReadableRoot)
        #expect(result.apps.isEmpty)
        let protected = [direct.path, nested.path, linked.path,
                         alias.appendingPathComponent("Direct.app").path,
                         alias.appendingPathComponent("Locked/Nested.app").path,
                         alias.appendingPathComponent("Linked.app").path]
        for path in protected {
            #expect(!AppState.isReachable(path, unreachableFolders: result.unlisted))
        }
        var grid = Grid(pages: [Page(items: protected.map {
            .app(AppRef(bundleID: nil, path: $0))
        })])
        _ = Reconciler.reconcile(&grid, installed: [installed("Other")], autoAdd: false,
                                 isReachable: { AppState.isReachable($0, unreachableFolders: result.unlisted) },
                                 pathExists: { _ in false })
        #expect(grid.allApps.map(\.path) == protected)
    }

    @Test func aReadableEmptyScanRemovesGoneAppsButKeepsThoseUnderMissingRoots() throws {
        let root = TempDir.url.appendingPathComponent("Apps")
        let missing = TempDir.url.appendingPathComponent("Missing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gone = AppRef(bundleID: "com.test.gone", path: root.appendingPathComponent("Gone.app").path)
        let unavailable = AppRef(bundleID: "com.test.unavailable", path: missing.appendingPathComponent("Unavailable.app").path)
        let state = makeState()
        state.replaceGrid(Grid(pages: [Page(items: [.app(gone), .app(unavailable)])]))

        let result = AppScanner.scanReporting(roots: [root, missing])
        #expect(result.apps.isEmpty && result.hasReadableRoot)
        state.catalogScanned(result.apps,
                             outside: AppState.OutsideRead(checked: [gone.path, unavailable.path]),
                             unlisted: result.unlisted,
                             disk: DiskState(missingRoots: [missing.path], mountedVolumes: []),
                             hasReadableRoot: result.hasReadableRoot)
        #expect(state.grid.allApps.map(\.id) == [unavailable.id])

        let failed = AppScanner.scanReporting(roots: [missing])
        #expect(!failed.hasReadableRoot)
        state.catalogScanned(failed.apps, outside: AppState.OutsideRead(checked: [unavailable.path]),
                             unlisted: failed.unlisted,
                             disk: DiskState(missingRoots: [missing.path], mountedVolumes: []),
                             hasReadableRoot: failed.hasReadableRoot)
        #expect(state.grid.allApps.map(\.id) == [unavailable.id])
    }

    @Test(arguments: [false, true], [false, true])
    func unreadableDirectoriesProtectTilesThroughEveryAlias(aliasFirst: Bool, nested: Bool) throws {
        let fm = FileManager.default
        let root = TempDir.url.appendingPathComponent("Real")
        let locked = nested ? root.appendingPathComponent("Locked") : root
        let alias = TempDir.url.appendingPathComponent("Alias")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let roots = aliasFirst ? [alias, root] : [root, alias]
        let result = AppScanner.scanReporting(roots: roots)
        let parents = [locked, nested ? alias.appendingPathComponent("Locked") : alias]
        let refs = parents.enumerated().map { i, parent in
            AppRef(bundleID: "com.test.locked\(i)", path: parent.appendingPathComponent("App\(i).app").path)
        }
        for ref in refs {
            #expect(!AppState.isReachable(ref.path, unreachableFolders: result.unlisted))
        }
        // A successful scan elsewhere must not turn the inaccessible apps into removals.
        var grid = Grid(pages: [Page(items: refs.map(GridItem.app))])
        _ = Reconciler.reconcile(&grid, installed: [installed("Other")], autoAdd: false,
                                isReachable: { AppState.isReachable($0, unreachableFolders: result.unlisted) },
                                pathExists: { _ in false })
        #expect(grid.allApps == refs)
        #expect(grid.recentlyPruned.isEmpty)
    }

    @Test func theScannerReportsFoldersItCouldNotList() throws {
        let root = TempDir.url.appendingPathComponent("Apps")
        let locked = root.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let missing = TempDir.url.appendingPathComponent("Missing")

        let result = AppScanner.scanReporting(roots: [root, missing])
        #expect(result.apps.isEmpty)
        // Folders found in a listing are named as the listing names them (/private/var, here).
        #expect(Set(result.unlisted.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
            == Set([locked.resolvingSymlinksInPath().path, missing.resolvingSymlinksInPath().path]))
    }

    @Test func aTileNotReadYetIsKeptUntilABackgroundReadFindsItGone() async throws {
        let state = makeState(["A"])
        state.catalogScanned([installed("A")])
        var g = state.grid
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: "/Users/x/Gone/B.app", name: "B")))
        state.replaceGrid(g) // as an undo or a load brings back a tile from outside the scan folders
        #expect(state.grid.allApps.map(\.name) == ["A", "B"], "not read yet: no disk access on the main thread")
        for _ in 0..<50 where state.grid.allApps.count > 1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.grid.allApps.map(\.name) == ["A"], "read off the main thread, found gone")
    }

    @Test func appsUnderAFolderTheScanCouldNotListAreKept() {
        let state = makeState(["A"])
        var g = state.grid
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: "/Volumes/NAS/Apps/B.app", name: "B")))
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.C", path: "/Users/x/Denied/C.app", name: "C")))
        state.replaceGrid(g)

        state.catalogScanned([installed("A")], unlisted: ["/Users/x/Denied"])
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"], "B's volume isn't mounted; C's folder couldn't be listed")
        state.catalogScanned([installed("A")])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"], "once listed, C's absence counts")
    }
}

@MainActor @Suite(.tempDir) struct OutsideAppTests {
    @Test func loadingAnOlderSpellingOfAKnownAppKeepsItsTile() async throws {
        let state = makeState()
        state.prefs.autoAddApps = false
        let scanned = installed("Zoom.us")
        let old = "/Applications/zoom.us.app"
        let ref = AppRef(bundleID: scanned.bundleID, path: old, name: "zoom.us", displayName: "Meetings")
        // The app is already known before loading the older layout.
        state.catalogScanned([scanned])
        state.catalogScanned([scanned])
        state.outsideReader = { paths in
            AppState.OutsideRead(checked: Set(paths), existing: [old])
        }
        state.replaceGrid(Grid(pages: [Page(items: [.app(ref)])]))
        while !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(state.grid.allApps.map(\.id) == [ref.id])
        #expect(state.grid.allApps.map(\.path) == [scanned.path])
        #expect(state.grid.allApps.first?.displayName == "Meetings")
        #expect(state.grid.recentlyPruned.isEmpty)
    }

    @Test func aScanChecksAnExcludedAppsOlderSpelling() throws {
        let path = try makeBundle("Zoom.us")
        let old = (path as NSString).deletingLastPathComponent + "/zoom.us.app"
        // Use a real alternate path on either filesystem format.
        if !FileManager.default.fileExists(atPath: old) {
            try FileManager.default.createSymbolicLink(atPath: old, withDestinationPath: path)
        }
        let scanned = InstalledApp(bundleID: "com.test.Zoom.us", path: path, name: "Zoom.us")
        let state = makeState()
        state.prefs.autoAddApps = false
        state.catalogScanned([scanned])
        state.apply { $0.removedBundleIDs.insert(old) }
        state.catalogScanned([scanned])

        #expect(state.grid.removedBundleIDs == [path])
        #expect(state.grid.allApps.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func olderOutsideReadsDoNotReplaceNewerScanResults(deleted: Bool, coveredByScan: Bool) async throws {
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        state.catalogScanned([installed("A")])
        let outside = InstalledApp(bundleID: "com.test.Outside", path: "/Elsewhere/Outside.app", name: "Outside")
        let updated = InstalledApp(bundleID: outside.bundleID, path: outside.path, name: "Updated")
        let latest = AppState.OutsideRead(apps: deleted ? [:] : [outside.path: updated], checked: [outside.path],
                                        existing: deleted ? [] : [outside.path])
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        state.outsideReader = { paths in
            let first = reads.withLock { $0 += 1; return $0 == 1 }
            if !first { return latest }
            release.wait()
            return AppState.OutsideRead(apps: [outside.path: outside], checked: Set(paths), existing: [outside.path])
        }
        var grid = state.grid
        grid.pages[0].items.append(.app(outside.makeRef()))
        state.replaceGrid(grid)
        while reads.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }

        // A newer scan supersedes this read. It may have started before the tile was added,
        // in which case it doesn't cover the outside app and a fresh read is needed.
        state.catalogScanned([installed("A")], outside: coveredByScan ? latest : AppState.OutsideRead())
        release.signal()
        while !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.grid.allApps.map(\.name) == (deleted ? ["A"] : ["A", "Updated"]))
        #expect(state.grid.recentlyPruned.map(\.app.path) == (deleted ? [outside.path] : []))
        #expect(reads.withLock { $0 } == (coveredByScan ? 1 : 2))
    }

    @Test func missingAppsUsesTheCachedExistenceOfAnOutsideCopy() {
        let state = makeState()
        state.prefs.autoAddApps = false
        let original = InstalledApp(bundleID: "com.test.A", path: "/Elsewhere/A.app", name: "A")
        let copy = installed("A")
        state.replaceGrid(Grid(pages: [Page(items: [.app(original.makeRef())])]))
        state.catalogScanned([copy], outside: AppState.OutsideRead(
            apps: [original.path: original], checked: [original.path], existing: [original.path]))

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.missingApps == [copy], "an existing outside copy does not claim the scanned copy")
    }

    /// A minimal app bundle in the test's folder, outside every scan folder.
    func makeBundle(_ name: String) throws -> String {
        let app = TempDir.url.appendingPathComponent("Elsewhere/\(name).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": "com.test.\(name)", "CFBundleName": name]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        return app.path
    }

    @Test func anAppRenamedInOtherCapitalsIsNotReadAsAnotherAppOutsideTheScan() throws {
        // The tile's old spelling still opens the app on a disk that ignores case, so reading it
        // as an app from elsewhere would keep the tile there and add the new spelling beside it.
        let path = try makeBundle("Zoom.us")
        let old = (path as NSString).deletingLastPathComponent + "/zoom.us.app"
        let state = makeState()
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: "com.test.Zoom.us", path: old, name: "zoom.us"))])]))
        state.catalogScanned([InstalledApp(bundleID: "com.test.Zoom.us", path: path, name: "Zoom.us")])
        #expect(state.grid.allApps.map(\.path) == [path])
    }

    @Test func rebuildingKeepsAppsAddedFromOutsideTheScanFolders() throws {
        let path = try makeBundle("Outside")
        let state = makeState(["A"])
        state.catalogScanned(["A", "B"].map(installed))
        state.addApps([InstalledApp(bundleID: "com.test.Outside", path: path, name: "Outside")])
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "Outside"])

        state.build(style: .alphabetical)
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "Outside"])
        #expect(state.selectableApps.map(\.path).contains(path), "still offered in Choose Apps")
    }
}
