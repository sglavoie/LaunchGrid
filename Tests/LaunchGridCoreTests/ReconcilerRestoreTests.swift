import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

extension ReconcilerTests {
    @Test func unreachableAppIsNotMovedOntoAnotherCopy() {
        let ext = AppRef(bundleID: "com.test.foo", path: "/Volumes/Ext/Foo.app", name: "Foo")
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(ext)])])
        let report = Reconciler.reconcile(&g, installed: [installed("Foo")], autoAdd: false,
                                          isReachable: { !$0.hasPrefix("/Volumes/Ext/") }, pathExists: { _ in false })
        #expect(report.moved.isEmpty && report.removed.isEmpty)
        #expect(g.allApps.map(\.path) == ["/Volumes/Ext/Foo.app"])
    }

    @Test func appBrieflyMissingReturnsToItsSlotFolderAndName() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("B")), .app(app("C")), .app(app("D"))])])
        let ids = g.pages[0].items.map(\.id)
        g.rename(ids[1], to: "Bee")
        let fid = g.group([ids[3]], name: "F")!
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let all = ["A", "B", "C", "D"].map { installed($0) }

        // An updater deletes B and D (D alone in its folder), then copies them back.
        let gone = Reconciler.reconcile(&g, installed: [all[0], all[2]], autoAdd: true, now: t0)
        #expect(gone.removed == ["Bee", "D"])
        #expect(titles(g.pages[0]) == ["A", "C"])
        let back = Reconciler.reconcile(&g, installed: all, autoAdd: true, now: t0 + 30)
        #expect(back.restored == ["Bee", "D"])
        #expect(back.added.isEmpty)
        #expect(titles(g.pages[0]) == ["A", "Bee", "C", "F"])
        #expect(g.item(ids[1])?.app?.displayName == "Bee", "same ref, same ID")
        #expect(g.folder(fid)?.apps.map(\.id) == [ids[3]])
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test func appMissingInsideAFolderReturnsToItsPlaceThere() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("B")), .app(app("C"))])])
        let fid = g.group(g.pages[0].items.map(\.id), name: "F")!
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("C")], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: ["A", "B", "C"].map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(g.folder(fid)?.apps.map(\.name) == ["A", "B", "C"])
    }

    @Test func folderEmptiedOverTwoScansComesBackWhole() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("Word")), .app(app("Excel"))])])
        let fid = g.group([g.pages[0].items[1].id, g.pages[0].items[2].id], name: "Office")!
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("Excel")], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false, now: t0 + 5)
        #expect(g.folder(fid) == nil)
        let back = Reconciler.reconcile(&g, installed: ["A", "Word", "Excel"].map { installed($0) }, autoAdd: false, now: t0 + 10)
        #expect(back.restored == ["Word", "Excel"])
        #expect(titles(g.pages[0]) == ["A", "Office"], "Word goes back in the folder, not beside it")
        #expect(g.folder(fid)?.apps.map(\.name) == ["Word", "Excel"], "in their old order")
    }

    @Test func appsPrunedOverTwoScansComeBackInOrder() {
        let all = ["A", "B", "C", "D"].map { installed($0) }
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: ["A", "B", "C", "D"].map { .app(app($0)) })])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [all[0], all[2], all[3]], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [all[0], all[3]], autoAdd: false, now: t0 + 5)
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: t0 + 10)
        #expect(titles(g.pages[0]) == ["A", "B", "C", "D"])
    }

    @Test func appsPrunedApartOverSeveralScansComeBackInOrder() {
        let all = ["A", "B", "C", "D"].map { installed($0) }
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: ["A", "B", "C", "D"].map { .app(app($0)) })])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [all[1], all[3]], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [all[1]], autoAdd: false, now: t0 + 5)
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: t0 + 10)
        #expect(titles(g.pages[0]) == ["A", "B", "C", "D"])
    }

    @Test func appsPrunedFromOneSlotInLaterScansComeBackInOrder() {
        let names = ["A", "B", "C", "D", "E", "F"]
        let all = names.map { installed($0) }
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: names.map { .app(app($0)) })])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: all.filter { ["A", "B", "D"].contains($0.name) }, autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: all.filter { ["A", "D"].contains($0.name) }, autoAdd: false, now: t0 + 5)
        _ = Reconciler.reconcile(&g, installed: [all[0]], autoAdd: false, now: t0 + 10)
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: t0 + 15)
        #expect(titles(g.pages[0]) == names)
    }

    @Test func aFolderPrunedInAnEarlierScanKeepsItsPlaceAmongItsNeighbours() {
        let first = Folder(name: "F1", apps: [app("A"), app("B")]), second = Folder(name: "F2", apps: [app("C")])
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.folder(first), .folder(second), .app(app("E"))]),
                                                  Page(items: [.app(app("Z"))])])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("C"), installed("Z")], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [installed("Z")], autoAdd: false, now: t0 + 5)
        _ = Reconciler.reconcile(&g, installed: ["A", "B", "C", "E", "Z"].map { installed($0) }, autoAdd: false, now: t0 + 10)
        #expect(titles(g.pages[0]) == ["F1", "F2", "E"])
    }

    @Test func pagesEmptiedInSeparateScansComeBackInOrder() {
        let all = ["A", "X", "Y"].map { installed($0) }
        var g = Grid(rows: 2, columns: 3, pages: all.map { Page(title: "P\($0.name)", items: [.app(app($0.name))]) })
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [all[0], all[2]], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [all[0]], autoAdd: false, now: t0 + 5)
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: t0 + 10)
        #expect(g.pages.map(\.title) == ["PA", "PX", "PY"])
    }

    @Test func appsPrunedInWavesAndRestoredComeBackAsTheyStood() {
        struct XorShift: RandomNumberGenerator {
            var s: UInt64
            mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
        }
        func layout(_ g: Grid) -> [[String]] {
            g.pages.map { $0.items.map { i in i.folder.map { "[" + $0.apps.map(\.name).joined(separator: ",") + "]" } ?? i.title } }
        }
        var failures: [Int] = []
        for seed in 1...600 {
            var r = XorShift(s: UInt64(seed) &* 0x9E37_79B9_7F4A_7C15 | 1)
            let rows = Int.random(in: 1...3, using: &r), columns = Int.random(in: 1...3, using: &r)
            var apps: [InstalledApp] = []
            func make() -> AppRef {
                let a = InstalledApp(bundleID: "com.fuzz.\(apps.count)", path: "/Fuzz/\(apps.count).app", name: "N\(apps.count)")
                apps.append(a)
                return a.makeRef()
            }
            var pages: [Page] = []
            for _ in 0..<Int.random(in: 1...4, using: &r) {
                let items = (0..<Int.random(in: 1...(rows * columns), using: &r)).map { _ -> GridItem in
                    Int.random(in: 0..<4, using: &r) == 0
                        ? .folder(Folder(name: "F", apps: (0..<Int.random(in: 1...3, using: &r)).map { _ in make() }))
                        : .app(make())
                }
                pages.append(Page(title: Bool.random(using: &r) ? "T\(pages.count)" : nil, items: items))
            }
            var g = Grid(rows: rows, columns: columns, pages: pages)
            g.normalize()
            let original = layout(g), titles = g.pages.map(\.title)
            var gone = Set<String>(), now = Date(timeIntervalSinceReferenceDate: 0)
            func scan() {
                now += 10
                let present = apps.filter { !gone.contains($0.path) }
                _ = Reconciler.reconcile(&g, installed: present, autoAdd: false, pathExists: { !gone.contains($0) }, now: now)
            }
            for _ in 0..<Int.random(in: 1...3, using: &r) {
                let left = apps.filter { !gone.contains($0.path) }
                guard left.count > 1 else { break }
                for a in left.shuffled(using: &r).prefix(Int.random(in: 1...(left.count - 1), using: &r)) { gone.insert(a.path) }
                scan()
            }
            if Bool.random(using: &r) {
                let back = Array(gone).shuffled(using: &r)
                for part in [back[..<(back.count / 2)], back[(back.count / 2)...]] where !part.isEmpty {
                    gone.subtract(part)
                    scan()
                }
            } else {
                gone = []
                scan()
            }
            if layout(g) != original || g.pages.map(\.title) != titles { failures.append(seed) }
        }
        #expect(failures.isEmpty)
    }

    @Test func folderTheUserUngroupedIsNotRecreatedOnRestore() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("B")), .app(app("C"))])])
        let fid = g.group(g.pages[0].items.map(\.id), name: "F")!
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("C")], autoAdd: false, now: t0)
        g.ungroup(fid)
        _ = Reconciler.reconcile(&g, installed: ["A", "B", "C"].map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(g.folder(fid) == nil)
        #expect(g.pages[0].items.allSatisfy { $0.app != nil })
        #expect(titles(g.pages[0]) == ["A", "B", "C"])
    }

    @Test(arguments: [false, true], [2, 6])
    func ungroupedAppsReturnInOrderOnTheFoldersNewPage(returnLastFirst: Bool, columns: Int) throws {
        let apps = ["A", "B", "C", "D", "E"].map { installed($0) }
        let sentinel = installed("Other")
        let folder = Folder(name: "Work", apps: apps.map { $0.makeRef() })
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        // Missing apps at the beginning, middle and end, including adjacent gaps.
        for missing in [[0, 1], [1, 3], [3, 4]] {
            var g = Grid(rows: 1, columns: columns, pages: [
                Page(items: [.folder(folder), .app(sentinel.makeRef())]), Page(title: "Destination"),
            ])
            let kept = apps.enumerated().filter { !missing.contains($0.offset) }.map(\.element) + [sentinel]
            let present = Set(kept.map(\.path))
            _ = Reconciler.reconcile(&g, installed: kept, autoAdd: false,
                                    pathExists: present.contains, now: now)
            g.move([folder.id], toPage: 1, at: 0)
            g.ungroup(folder.id)
            // The remembered positions must survive quitting while an update is underway.
            g = try GridStore.decode(GridStore.encode(g))
            let first = apps[returnLastFirst ? missing[1] : missing[0]]
            let partial = kept + [first]
            _ = Reconciler.reconcile(&g, installed: partial, autoAdd: false,
                                    pathExists: Set(partial.map(\.path)).contains, now: now + 5)
            _ = Reconciler.reconcile(&g, installed: apps + [sentinel], autoAdd: false, now: now + 10)

            #expect(g.pages[0].items.map(\.title) == ["Other"])
            #expect(g.pages.dropFirst().flatMap(\.items).map(\.id) == folder.apps.map(\.id))
            #expect(g.pages.allSatisfy { $0.items.count <= g.capacity })
            #expect(g.recentlyPruned.isEmpty)
        }
    }

    @Test func restoreSkipsAReplacementTheUserRemoved() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false, now: t0)
        g.removedBundleIDs.insert("com.other")
        // B's path comes back holding a different app, which the user has excluded.
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B", id: "com.other")], autoAdd: false, now: t0 + 5)
        #expect(g.allApps.map(\.name) == ["A"])
    }

    @Test func restoredAppSkipsNeighboursThatNeverCameBack() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let all = ["A", "B", "C", "D"].map { installed($0) }
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: ["A", "B", "C", "D"].map { .app(app($0)) })])
        _ = Reconciler.reconcile(&g, installed: [all[0], all[3]], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [all[0], all[2], all[3]], autoAdd: false, now: t0 + 5)
        #expect(titles(g.pages[0]) == ["A", "C", "D"], "after A, not one slot late because B is still gone")
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: t0 + 10)
        #expect(titles(g.pages[0]) == ["A", "B", "C", "D"])

        // Every neighbour before it gone: back to the start.
        var h = Grid(rows: 2, columns: 3, pages: [Page(items: ["A", "B", "C"].map { .app(app($0)) })])
        _ = Reconciler.reconcile(&h, installed: [all[2]], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&h, installed: [all[1], all[2]], autoAdd: false, now: t0 + 5)
        #expect(titles(h.pages[0]) == ["B", "C"])
    }

    @Test func removingOneCopyLeavesTheOtherIncludable() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let betaApp = installed("Xcode-beta", id: "com.apple.dt.Xcode")
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(xcode)])])
        #expect(Reconciler.missingApps(in: g, installed: [InstalledApp(xcode), betaApp]) == [betaApp],
                "a second copy counts as missing")
        Reconciler.add([betaApp], to: &g)
        let betaID = g.allApps[1].id
        g.remove([betaID])
        #expect(g.removedBundleIDs == [betaApp.path])
        _ = Reconciler.reconcile(&g, installed: [InstalledApp(xcode), betaApp], autoAdd: true)
        #expect(g.allApps.map(\.name) == ["Xcode"])
        g.remove([g.allApps[0].id], installed: [InstalledApp(xcode), betaApp])
        #expect(g.removedBundleIDs == [betaApp.path, xcode.path], "each copy by path")
    }

    @Test func appMissingPastTheWindowIsAddedAsNew() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("B")), .app(app("A"))])])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: true, now: t0)
        let later = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: true,
                                         now: t0 + Reconciler.restoreWindow + 1)
        #expect(later.restored.isEmpty && later.added == ["B"])
        #expect(titles(g.pages[0]) == ["A", "B"])
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test func prunedAppTheUserThenRemovedStaysOut() {
        var g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: true, now: t0)
        g.removedBundleIDs.insert("com.test.b")
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: true, now: t0 + 5)
        #expect(g.allApps.map(\.name) == ["A"])
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test func restoreIntoAFullPageSpillsTheLastItem() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("B"))])])
        _ = Reconciler.reconcile(&g, installed: [installed("B")], autoAdd: false, now: t0)
        Reconciler.add([installed("C")], to: &g)
        #expect(g.pages.map(titles) == [["B", "C"]])
        let back = Reconciler.reconcile(&g, installed: ["A", "B", "C"].map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(back.restored == ["A"])
        #expect(g.pages.map(titles) == [["A", "B"], ["C"]])
    }

    @Test func restoreOnAPageThatIsGoneUsesTheFirstFreeSlot() {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("C"))]), Page(items: [.app(app("D"))])])
        g.restore(PrunedApp(app: app("B"), prunedAt: Date(), pageID: UUID(), index: 0))
        #expect(g.pages.map(titles) == [["A", "C"], ["D", "B"]])

        // Through the reconciler: the user emptied and deleted the page meanwhile.
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var h = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A"))]), Page(items: [.app(app("B")), .app(app("X"))])])
        _ = Reconciler.reconcile(&h, installed: [installed("A"), installed("X")], autoAdd: false, now: t0)
        h.move([h.pages[1].items[0].id], toPage: 0, at: 1)
        h.removeEmptyPages()
        _ = Reconciler.reconcile(&h, installed: ["A", "B", "X"].map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(h.pages.map(titles) == [["A", "X", "B"]])
    }

    @Test func aPageThePruneEmptiesGoesAndComesBackWithItsApps() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var g = Grid(rows: 1, columns: 2, pages: [
            Page(items: [.app(app("A"))]),
            Page(title: "Games", items: [.app(app("B"))]),
            Page(items: [.app(app("C"))]),
            Page(title: "Made by hand"),
        ])
        g.group([g.pages[1].items[0].id], name: "F")
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("C")], autoAdd: false, now: t0)
        #expect(g.pages.map(titles) == [["A"], ["C"], []], "an empty page the user made stays")
        #expect(g.recentlyPruned.first?.pageEmptied == true)

        _ = Reconciler.reconcile(&g, installed: ["A", "B", "C"].map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(g.pages.map(titles) == [["A"], ["F"], ["C"], []])
        #expect(g.pages[1].title == "Games")
        #expect(g.pages[1].items[0].folder?.apps.map(\.name) == ["B"])
    }

    /// An app alone on the last page leaves during an update, an edit carries the end of the
    /// page before onto a new page, and the app's page comes back after it, not ahead of it.
    @Test(arguments: ["delete", "resize", "ungroup", "deleteOnlyPage"])
    func anEmptiedPageComesBackAfterItemsAnEditCarriedOntoNewPages(edit: String) {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let names = ["A0", "A1", "A2", "A3", "A4", "A9"]
        var g: Grid, gone: String, expected: [[String]]
        switch edit {
        case "delete":
            g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A0")), .app(app("A1"))]),
                                                  Page(items: [.app(app("A2")), .app(app("A3"))]),
                                                  Page(items: [.app(app("A4"))])])
            (gone, expected) = ("A4", [["A0", "A1"], ["A2", "A3"], ["A4"]])
        case "resize":
            g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A0")), .app(app("A1")), .app(app("A2"))]),
                                                  Page(items: [.app(app("A3"))])])
            (gone, expected) = ("A3", [["A0", "A1"], ["A2"], ["A3"]])
        case "ungroup":
            g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A0")), .app(app("A1")), .app(app("A2")),
                                                               .app(app("A9"))]),
                                                  Page(items: [.app(app("A3"))])])
            g.group([g.pages[0].items[1].id, g.pages[0].items[2].id], name: "F")
            (gone, expected) = ("A3", [["A0", "A1", "A2"], ["A9"], ["A3"]])
        default:
            g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A0"))]), Page(items: [.app(app("A1"))])])
            (gone, expected) = ("A1", [["A0"], ["A1"]])
        }
        _ = Reconciler.reconcile(&g, installed: names.filter { $0 != gone }.map { installed($0) },
                                 autoAdd: false, pathExists: { !$0.hasSuffix("/\(gone).app") }, now: t0)
        #expect(g.recentlyPruned.first?.pageEmptied == true)
        switch edit {
        case "delete": g.deletePage(1)
        case "resize": g.resize(rows: 1, columns: 2)
        case "ungroup": g.ungroup(g.pages[0].items[1].id)
        default: g.deletePage(0)
        }
        _ = Reconciler.reconcile(&g, installed: names.map { installed($0) }, autoAdd: false, now: t0 + 5)
        #expect(g.pages.map(titles) == expected)
    }

    @Test func theOnlyPageComesBackWithoutABlankOneBeside() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var g = Grid(rows: 2, columns: 2, pages: [Page(title: "Mine", items: [.app(app("A"))])])
        _ = Reconciler.reconcile(&g, installed: [installed("B")], autoAdd: false, now: t0)
        #expect(g.pages.map(titles) == [[]])
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: false, now: t0 + 5)
        #expect(g.pages.map(titles) == [["A"]])
        #expect(g.pages[0].title == "Mine")
    }

    @Test func pagesEmptiedTogetherComeBackInPlaceWhateverTheOrder() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        let names = ["A", "X", "Y", "C"]
        for returning in [["X", "Y"], ["Y", "X"]] {
            var g = Grid(rows: 1, columns: 1, pages: names.map { Page(items: [.app(app($0))]) })
            _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("C")], autoAdd: false, now: t0)
            #expect(g.pages.map(titles) == [["A"], ["C"]])
            var back = ["A", "C"]
            for (i, name) in returning.enumerated() {
                back.append(name)
                _ = Reconciler.reconcile(&g, installed: back.map { installed($0) }, autoAdd: false, now: t0 + Double(i + 1))
            }
            #expect(g.pages.map(titles) == names.map { [$0] }, "returning \(returning)")
        }
    }

    @Test func aPageEmptiedLaterStillComesBackForAnAppPrunedEarlier() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A"))]), Page(title: "P", items: [.app(app("B")), .app(app("C"))])])
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("C")], autoAdd: false, now: t0)
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false, now: t0 + 5)
        #expect(g.pages.map(titles) == [["A"]])
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: false, now: t0 + 10)
        #expect(g.pages.map(titles) == [["A"], ["B"]])
        #expect(g.pages[1].title == "P")
    }

    @Test func aMemoryEntryFromTheFutureExpires() {
        let t0 = Date(timeIntervalSinceReferenceDate: 0)
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A"))])])
        g.recentlyPruned = [PrunedApp(app: app("B"), prunedAt: t0 + 365 * 86400, pageID: g.pages[0].id, index: 0)]
        _ = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false, now: t0)
        #expect(g.recentlyPruned.isEmpty)
        _ = Reconciler.reconcile(&g, installed: [installed("A"), installed("B")], autoAdd: false, now: t0 + 5)
        #expect(g.allApps.map(\.name) == ["A"])
    }

    @Test func anAppAtItsRealPathTakesThePathTheScanListsItAt() {
        let scanned = installed("Safari", path: "/Applications/Safari.app")
        let real = "/System/Cryptexes/App/System/Applications/Safari.app"
        let aliases = [real: scanned.path]
        // Browse gives the real path; the scan, the link in /Applications.
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A"))])])
        Reconciler.add([installed("Safari", path: real)], to: &g, installed: [installed("A"), scanned], aliases: aliases)
        #expect(g.allApps.map(\.path) == ["/Applications/A.app", scanned.path])

        // One added at its real path before, with apps added automatically: one Safari, not two.
        var h = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A")), .app(AppRef(bundleID: scanned.bundleID, path: real, name: "Safari"))])])
        _ = Reconciler.reconcile(&h, installed: [installed("A"), scanned], autoAdd: true, pathExists: { _ in true }, aliases: aliases)
        #expect(h.allApps.map(\.path) == ["/Applications/A.app", scanned.path])
    }

    @Test func anAppWhoseBundleIDCantBeReadStaysItself() {
        let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(xcode)])])
        let now = [InstalledApp(bundleID: nil, path: xcode.path, name: "Xcode"),
                   installed("Xcode-beta", id: "com.apple.dt.Xcode", path: "/Applications/Xcode-beta.app")]
        let report = Reconciler.reconcile(&g, installed: now, autoAdd: false, pathExists: { _ in true })
        #expect(report.moved.isEmpty)
        #expect(g.allApps.map(\.path) == [xcode.path])
        #expect(g.allApps.first?.bundleID == xcode.bundleID, "keeps the ID it had")
    }

    @Test func pruneMemoryKeepsTheNewestEntries() {
        let names = (0..<(Reconciler.pruneMemory + 5)).map { String(format: "App%03d", $0) }
        var g = Grid(rows: 15, columns: 15, pages: [Page(items: names.map { .app(app($0)) })])
        _ = Reconciler.reconcile(&g, installed: [installed("Keep")], autoAdd: false)
        #expect(g.recentlyPruned.count == Reconciler.pruneMemory)
        #expect(g.recentlyPruned.first?.app.name == "App005", "oldest first out")
        #expect(g.recentlyPruned.last?.app.name == names.last)
    }

    @Test func pruneMissingOffKeepsAppsAndRemembersNothing() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A")), .app(app("Gone"))])])
        let report = Reconciler.reconcile(&g, installed: [installed("A")], autoAdd: false, pruneMissing: false)
        #expect(report.removed.isEmpty)
        #expect(titles(g.pages[0]) == ["A", "Gone"])
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test func addDropsAnAppListedTwice() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A"))])])
        Reconciler.add([installed("B"), installed("B"), installed("A")], to: &g)
        #expect(g.allApps.map(\.name) == ["A", "B"])
    }

    @Test func appWithoutBundleIDMatchesByPath() {
        var g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(AppRef(bundleID: nil, path: "/Applications/X.app"))])])
        _ = Reconciler.reconcile(&g, installed: [InstalledApp(bundleID: nil, path: "/Applications/X.app", name: "X")], autoAdd: true)
        #expect(g.allApps.count == 1)
    }
}
