import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

extension ReconcilerTests {
    @Test func addsNewAppsWhenAutoAddIsOn() {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A"), installed("C"), installed("B")], autoAdd: true)
        #expect(report.added == ["B", "C"])
        #expect(g.pages.map(titles) == [["A", "B"], ["C"]])
    }

    @Test func newAppsGoAtTheEndNotIntoEarlierGaps() {
        var g = Grid(rows: 1, columns: 4, pages: [
            Page(title: "Dev", items: [.app(app("A"))]),
            Page(title: "Games", items: [.app(app("C")), .app(app("D")), .app(app("E"))]),
        ])
        _ = Reconciler.reconcile(&g, installed: ["A", "C", "D", "E", "Y", "Z"].map { installed($0) }, autoAdd: true)
        #expect(g.pages.map(titles) == [["A"], ["C", "D", "E", "Y"], ["Z"]])

        Reconciler.add([installed("X")], to: &g)
        #expect(g.pages.map(titles) == [["A"], ["C", "D", "E", "Y"], ["Z", "X"]], "Add Missing Apps too")
    }

    @Test func anAppRenamedInOtherCapitalsKeepsItsTile() {
        // The disk ignores case, so the old spelling still exists: it isn't a move nor a prune.
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("zoom.us", id: "us.zoom.xos"))])])
        let zoom = installed("Zoom.us", id: "us.zoom.xos")
        let report = Reconciler.reconcile(&g, installed: [zoom], autoAdd: true, pathExists: { _ in true })
        #expect(g.allApps.map(\.path) == ["/Applications/Zoom.us.app"])
        #expect(report.added.isEmpty && report.removed.isEmpty)

        // Nor does adding it by hand make a second tile.
        Reconciler.add([installed("ZOOM.US", id: "us.zoom.xos")], to: &g)
        #expect(g.allApps.count == 1)
    }

    @Test func aDuplicateLeftByACaseOnlyRenameIsDropped() {
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("zoom.us", id: "us.zoom.xos")), .app(app("Zoom.us", id: "us.zoom.xos"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("Zoom.us", id: "us.zoom.xos")], autoAdd: true, pathExists: { _ in true })
        #expect(g.allApps.map(\.path) == ["/Applications/Zoom.us.app"])
        #expect(report.duplicatesDropped == 1)
    }

    @Test func doesNotAddWhenAutoAddIsOff() {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A"))])])
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: false)
        #expect(g.allApps.map(\.name) == ["A"])
    }

    @Test func removesUninstalledAppsAndEmptyFolders() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        g.group([g.pages[0].items[1].id], name: "F")
        let report = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: true)
        #expect(report.removed == ["B"])
        #expect(titles(g.pages[0]) == ["A"])
    }

    @Test func emptyScanNeverPrunes() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A"))])])
        _ = Reconciler.reconcile(&g, installed: [], autoAdd: true)
        #expect(g.allApps.count == 1)
    }

    @Test func readableEmptyScanPrunesOnlyReachableMissingApps() {
        let gone = app("Gone")
        let offline = AppRef(bundleID: "com.test.offline", path: "/Volumes/Offline/Offline.app")
        let present = app("Present")
        var g = Grid(pages: [Page(items: [.app(gone), .app(offline), .app(present)])])
        let report = Reconciler.reconcile(&g, installed: [], autoAdd: true, pruneOnEmpty: true,
                                          isReachable: { $0 != offline.path }, pathExists: { $0 == present.path })
        #expect(report.removed == ["Gone"])
        #expect(g.allApps.map(\.path) == [offline.path, present.path])
    }

    @Test func unreachableAppsAreKept() {
        let ext = AppRef(bundleID: "com.test.ext", path: "/Volumes/Drive/Ext.app")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(ext), .app(app("Gone"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: true,
                                          isReachable: { !$0.hasPrefix("/Volumes/Drive/") })
        #expect(report.removed == ["Gone"])
        #expect(titles(g.pages[0]) == ["A", "Ext"])
    }

    @Test func movedAppKeepsItsSlot() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A"), installed("B", path: "/Users/x/Applications/B.app")],
                                          autoAdd: true)
        #expect(report.moved == ["B"])
        #expect(g.pages[0].items[1].app?.path == "/Users/x/Applications/B.app")
    }

    @Test func respectsRemovedList() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        g.remove([g.pages[0].items[1].id])
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: true)
        #expect(g.allApps.map(\.name) == ["A"])

        let missing = Reconciler.missingApps(in: g, installed: [installed("A"), installed("B")])
        #expect(missing.map(\.name) == ["B"])
        Reconciler.add(missing, to: &g)
        #expect(g.removedBundleIDs.isEmpty)
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: true)
        #expect(g.allApps.map(\.name) == ["A", "B"])
    }

    @Test func choosingAppsRemovesExcludedAndAddsIncluded() {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A"))]), Page(items: [.app(app("B"))])])
        g.group([g.pages[0].items[0].id], name: "F")
        g.removedBundleIDs = ["com.test.c"]
        Reconciler.choose(include: [installed("C")], exclude: [installed("A"), installed("B"), installed("D")], in: &g)
        #expect(g.pages.map(titles) == [["C"]], "emptied folder and page go")
        #expect(g.removedBundleIDs == ["com.test.a", "com.test.b", "com.test.d"])
        _ = Reconciler.reconcile(&g, installed: ["A", "B", "C", "D"].map { installed($0) }, autoAdd: true)
        #expect(g.allApps.map(\.name) == ["C"], "scans keep excluded apps out")
    }

    @Test func excludingAnAppAlsoTakesItsTileLeftAtAStalePath() {
        let old = AppRef(bundleID: "com.x", path: "/Volumes/Gone/Old/X.app", name: "X")
        let x = installed("X", id: "com.x")
        let start = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(old), .app(x.makeRef()), .app(app("C"))])])
        var g = start
        Reconciler.choose(include: [], exclude: [x], in: &g, installed: [x, InstalledApp(old)],
                          isStale: { $0 == old.path })
        #expect(g.allApps.map(\.name) == ["C"], "the stale tile isn't another copy")
        #expect(g.removedBundleIDs == ["com.x"])

        // On an unmounted volume it may well be a second copy: it stays, and only this one is excluded.
        g = start
        Reconciler.choose(include: [], exclude: [x], in: &g, installed: [x, InstalledApp(old)])
        #expect(g.allApps.map(\.path) == [old.path, "/Applications/C.app"])
        #expect(g.removedBundleIDs == [x.path])
    }

    @Test func dropsDuplicatesAndRefreshesNames() {
        var a2 = app("A")
        a2.name = "Old"
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(a2), .app(app("A"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false)
        #expect(report.duplicatesDropped == 1)
        #expect(g.allApps.map(\.name) == ["A"])
    }

    @Test func pathMatchWithADifferentBundleIDAdoptsTheNewIdentity() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A"), installed("B", id: "com.vendor.b")],
                                          autoAdd: true, pathExists: { _ in true })
        #expect(report.removed.isEmpty && report.added.isEmpty)
        #expect(g.allApps.map(\.bundleID) == ["com.test.a", "com.vendor.b"])
    }

    @Test func pathMatchWithADifferentBundleIDFollowsTheOriginalWhenItMoved() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A"), installed("B", id: "com.other"),
                                                          installed("B2", id: "com.test.b", path: "/Users/x/Applications/B.app")],
                                          autoAdd: false, pathExists: { _ in true })
        #expect(report.moved == ["B2"])
        #expect(g.pages[0].items[1].app?.path == "/Users/x/Applications/B.app")
    }

    @Test func anUpdateThatChangesTheBundleIDKeepsTheTileOnItsOwnPath() {
        // An old copy of Foo sat in ~/Applications all along, off the grid. An update then gives
        // /Applications/Foo.app a new bundle ID: the tile stays with the updated app.
        let old = installed("Foo", id: "com.old.foo", path: "/Users/u/Applications/Foo.app")
        let updated = installed("Foo", id: "com.new.foo")
        for autoAdd in [false, true] {
            var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("Foo", id: "com.old.foo"))])])
            let report = Reconciler.reconcile(&g, installed: [updated, old], autoAdd: autoAdd, pathExists: { _ in true },
                                              wasInstalledBefore: { $0 == old.path })
            #expect(report.moved.isEmpty)
            #expect(g.pages[0].items[0].app?.path == "/Applications/Foo.app")
            #expect(g.pages[0].items[0].app?.bundleID == "com.new.foo")
            // With auto-add, the old copy is the one added, not the updated app a second time.
            #expect(g.allApps.map(\.path) == (autoAdd ? [updated.path, old.path] : [updated.path]))
        }
    }

    @Test func copiesSharingABundleIDStayApart() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        let apps = [installed("Xcode-beta", id: "com.apple.dt.Xcode"), installed("Xcode", id: "com.apple.dt.Xcode")]
        let report = Reconciler.reconcile(&g, installed: apps, autoAdd: true)
        #expect(report.moved.isEmpty)
        #expect(g.allApps.map(\.path) == ["/Applications/Xcode.app", "/Applications/Xcode-beta.app"])

        // Only when Xcode.app itself is gone does its ref follow the bundle ID.
        var h = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        _ = Reconciler.reconcile(&h, installed: [apps[0]], autoAdd: false, pathExists: { _ in true })
        #expect(h.allApps.map(\.path) == ["/Applications/Xcode.app"],
                "Xcode.app still exists on disk: not moved onto the beta, nor pruned")
        var i = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        let moved = Reconciler.reconcile(&i, installed: [apps[0]], autoAdd: false, pathExists: { _ in false })
        #expect(moved.moved == ["Xcode-beta"])
    }

    @Test func aGoneAppDoesNotBecomeACopyThatWasThereAllAlong() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let beta = installed("Xcode-beta", id: "com.apple.dt.Xcode")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        // Xcode.app is deleted; the beta, never added, was installed beside it.
        let report = Reconciler.reconcile(&g, installed: [beta], autoAdd: false, pathExists: { _ in false },
                                          wasInstalledBefore: { $0 == beta.path })
        #expect(report.moved.isEmpty && report.removed == ["Xcode"])
        #expect(g.allApps.isEmpty)
        #expect(Reconciler.missingApps(in: Grid(pages: [Page(items: [.app(xcode)])]), installed: [beta],
                                       pathExists: { _ in false },
                                       wasInstalledBefore: { $0 == beta.path }) == [beta],
                "nor does it stand for the beta in Add Missing Apps")

        // Renamed: the copy with another name is new, so it is the same app.
        var h = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        let renamed = Reconciler.reconcile(&h, installed: [beta], autoAdd: false, pathExists: { _ in false },
                                           wasInstalledBefore: { _ in false })
        #expect(renamed.moved == ["Xcode-beta"])
    }

    @Test func aTileStillOnDiskReservesNoCopyFromARename() {
        // Foo.app was renamed Foo Pro.app; another copy, in Downloads, sits outside the scan
        // and is named Foo Pro too. It stays put, so it must not keep the rename from following.
        let downloads = AppRef(bundleID: "com.foo", path: "/Users/u/Downloads/Foo Pro.app", name: "Foo Pro")
        let foo = AppRef(bundleID: "com.foo", path: "/Applications/Foo.app", name: "Foo")
        let pro = installed("Foo Pro", id: "com.foo")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(downloads), .app(foo)])])
        let fooID = g.allApps[1].id
        let report = Reconciler.reconcile(&g, installed: [pro], autoAdd: true, pathExists: { $0 == downloads.path })
        #expect(report.moved == ["Foo Pro"] && report.removed.isEmpty && report.added.isEmpty)
        #expect(g.allApps.map(\.path) == [downloads.path, pro.path])
        #expect(g.allApps[1].id == fooID, "the renamed app keeps its tile")
        #expect(Reconciler.missingApps(in: Grid(pages: [Page(items: [.app(downloads), .app(foo)])]), installed: [pro],
                                       pathExists: { $0 == downloads.path }).isEmpty,
                "nor does the Downloads copy leave the rename missing")
    }

    @Test func movedRefSkipsACopyTheUserRemoved() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let beta = installed("Xcode-beta", id: "com.apple.dt.Xcode")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        Reconciler.add([beta], to: &g, installed: [InstalledApp(xcode)])
        g.remove([g.allApps[1].id], installed: [InstalledApp(xcode), beta])
        #expect(g.removedBundleIDs == [beta.path])
        // Xcode.app is deleted: its tile must not take over the excluded beta.
        let report = Reconciler.reconcile(&g, installed: [beta], autoAdd: true, pathExists: { _ in false })
        #expect(report.moved.isEmpty && report.added.isEmpty)
        #expect(g.allApps.isEmpty)
    }

    @Test func movedRefFollowsTheCopyWithItsFileName() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        let copies = [installed("Xcode-beta", id: "com.apple.dt.Xcode"),
                      installed("Xcode", id: "com.apple.dt.Xcode", path: "/Applications/Dev/Xcode.app")]
        let report = Reconciler.reconcile(&g, installed: copies, autoAdd: true, pathExists: { _ in false })
        #expect(report.moved == ["Xcode"])
        #expect(g.allApps.map(\.path) == ["/Applications/Dev/Xcode.app", "/Applications/Xcode-beta.app"])
    }

    @Test func aTileDoesNotTurnIntoAnExcludedAppAtItsPath() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A"))])],
                     removedBundleIDs: ["com.vendor.new"])
        let report = Reconciler.reconcile(&g, installed: [installed("A", id: "com.vendor.new"), installed("B")],
                                          autoAdd: false, pathExists: { _ in true })
        #expect(report.removed == ["A"])
        #expect(g.allApps.isEmpty)
    }

    @Test func aMovedTileHidesOnlyOneCopyFromMissingApps() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(xcode)])])
        let moved = installed("Xcode", id: "com.apple.dt.Xcode", path: "/Applications/Dev/Xcode.app")
        let beta = installed("Xcode-beta", id: "com.apple.dt.Xcode")
        #expect(Reconciler.missingApps(in: g, installed: [beta, moved], pathExists: { _ in false }) == [beta],
                "the moved Xcode is the tile's; the beta is still missing")
    }

    @Test func anExcludedCopyIsStillOfferedByMissingApps() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let excluded = installed("Xcode", id: original.bundleID, path: "/Applications/Old/Xcode.app")
        let moved = installed("Xcode", id: original.bundleID, path: "/Applications/Dev/Xcode.app")
        let g = Grid(pages: [Page(items: [.app(original.makeRef())])], removedBundleIDs: [excluded.path])

        #expect(Reconciler.missingApps(in: g, installed: [excluded, moved], pathExists: { _ in false }) == [excluded],
                "the tile can follow the included copy; the excluded copy must remain available to add")
        #expect(Reconciler.missingApps(in: g, installed: [excluded], pathExists: { _ in false }) == [excluded],
                "a stale tile cannot claim a copy the reconciler refuses to follow")
    }

    @Test func anExistingUnscannedAppDoesNotHideAnotherCopyFromMissingApps() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let original = dir.appendingPathComponent("A.app")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ref = installed("A", path: original.path).makeRef()
        let grid = Grid(pages: [Page(items: [.app(ref)])])
        let copy = installed("A")

        #expect(Reconciler.missingApps(in: grid, installed: [copy]) == [copy])
        try FileManager.default.removeItem(at: original)
        #expect(Reconciler.missingApps(in: grid, installed: [copy]).isEmpty,
                "once the original is gone, the tile can represent its moved copy")
    }

    @Test func aTileOnAnEjectedVolumeHidesNoInstalledCopy() {
        let ext = AppRef(bundleID: "com.foo", path: "/Volumes/Ext/Foo.app", name: "Foo")
        let g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(ext)])])
        let local = installed("Foo", id: "com.foo")
        #expect(Reconciler.missingApps(in: g, installed: [local], isReachable: { !$0.hasPrefix("/Volumes/Ext/") }) == [local])
        #expect(Reconciler.missingApps(in: g, installed: [local], pathExists: { _ in false }).isEmpty,
                "reachable and gone: it moved there")
    }

    @Test func aRestoredAppWhoseNeighboursAreAllGoneGoesToTheStart() {
        let ids = (0..<3).map { _ in UUID() }
        #expect(Grid.slot(after: [UUID(), UUID(), UUID(), UUID()], fallback: 3, in: ids) == 0,
                "four remembered (some pruned earlier) for slot 3")
        #expect(Grid.slot(after: [UUID(), UUID()], fallback: 3, in: ids) == 3)
        #expect(Grid.slot(after: [ids[1]], fallback: 0, in: ids) == 2)
    }
}
