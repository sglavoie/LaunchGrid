import Foundation
import Testing
@testable import LaunchGridCore

func app(_ name: String, id: String? = nil) -> AppRef {
    AppRef(bundleID: id ?? "com.test.\(name.lowercased())", path: "/Applications/\(name).app", name: name)
}

func titles(_ page: Page) -> [String] { page.items.map(\.title) }

@Suite struct GridOpsTests {
    func grid(_ names: [[String]], rows: Int = 1, columns: Int = 3) -> Grid {
        Grid(rows: rows, columns: columns, pages: names.map { Page(items: $0.map { .app(app($0)) }) })
    }

    @Test func insertSpillsOverflowOntoNewPage() {
        var g = grid([["A", "B", "C"]])
        g.insert([.app(app("X"))], page: 0, at: 0)
        #expect(g.pages.count == 2)
        #expect(titles(g.pages[0]) == ["X", "A", "B"])
        #expect(titles(g.pages[1]) == ["C"])
    }

    @Test func overflowCascadesAcrossPages() {
        var g = grid([["A", "B", "C"], ["D", "E", "F"]])
        g.insert([.app(app("X"))], page: 0, at: 1)
        #expect(g.pages.map(titles) == [["A", "X", "B"], ["C", "D", "E"], ["F"]])
    }

    @Test func moveUsesIndexAfterRemoval() {
        var g = grid([["A", "B", "C"]])
        let a = g.pages[0].items[0].id
        g.move([a], toPage: 0, at: 2)
        #expect(titles(g.pages[0]) == ["B", "C", "A"])
    }

    @Test func movingAFoldersLastAppOutOfAFullPageSpillsNothing() {
        let x = app("X")
        var g = Grid(rows: 1, columns: 4, pages: [
            Page(items: [.app(app("A")), .folder(Folder(name: "F", apps: [x])), .app(app("B")), .app(app("C"))]),
            Page(items: [.app(app("D"))]),
        ])
        g.move([x.id], toPage: 0, at: 0)
        #expect(g.pages.map(titles) == [["X", "A", "B", "C"], ["D"]])
    }

    @Test(arguments: 0...4)
    func movingAFoldersLastAppUsesTheDisplayedGap(gap: Int) {
        let x = app("X")
        var g = Grid(rows: 1, columns: 4, pages: [
            Page(items: [.app(app("A")), .folder(Folder(name: "F", apps: [x])), .app(app("B")), .app(app("C"))]),
            Page(items: [.app(app("D"))]),
        ])
        var expected = ["A", "B", "C"]
        // The displayed gap still counts the folder which moving X empties.
        expected.insert("X", at: gap > 1 ? gap - 1 : gap)
        g.move([x.id], toPage: 0, at: gap)
        #expect(g.pages.map(titles) == [expected, ["D"]])
    }

    @Test func moveAcrossPagesAndMultiSelect() {
        var g = grid([["A", "B", "C"], ["D"]])
        let ids = [g.pages[0].items[0].id, g.pages[0].items[2].id]
        g.move(ids, toPage: 1, at: 1)
        #expect(g.pages.map(titles) == [["B"], ["D", "A", "C"]])
    }

    @Test func movingAppsOutOfSeveralFoldersUsesTheFreedSlots() {
        let (x, y) = (app("X"), app("Y"))
        var g = Grid(rows: 1, columns: 4, pages: [Page(items: [
            .folder(Folder(name: "F", apps: [x])), .app(app("A")),
            .folder(Folder(name: "G", apps: [y])), .app(app("B")),
        ])])
        g.move([x.id, y.id], toPage: 0, at: 4)
        #expect(g.pages.map(titles) == [["A", "B", "X", "Y"]])
    }

    @Test func movingMultipleAppsOutOfAFolderStillSpillsDisplacedItems() {
        let (x, y) = (app("X"), app("Y"))
        var g = Grid(rows: 1, columns: 4, pages: [
            Page(items: [.app(app("A")), .folder(Folder(name: "F", apps: [x, y])), .app(app("B")), .app(app("C"))]),
            Page(items: [.app(app("D"))]),
        ])
        g.move([x.id, y.id], toPage: 0, at: 4)
        #expect(g.pages.map(titles) == [["A", "B", "X", "Y"], ["C", "D"]])
    }

    @Test func itemsMovedOntoTheEndOfAFullPageStayOnIt() {
        var g = grid([["A", "B", "C"], ["D", "E"]])
        let (d, e) = (g.pages[1].items[0].id, g.pages[1].items[1].id)
        g.move([d], toPage: 0, at: 3)
        #expect(g.pages.map(titles) == [["A", "B", "D"], ["C", "E"]], "C is displaced, not D")
        g.removingEmptiedPages { $0.move([d, e], toPage: 0, at: 3) }
        #expect(g.pages.map(titles) == [["A", "D", "E"], ["B", "C"]])
    }

    @Test func groupCreatesFolderAtAnchorAndFlattensFolders() {
        var g = grid([["A", "B", "C"]])
        let (a, c) = (g.pages[0].items[0].id, g.pages[0].items[2].id)
        let folderID = g.group([c, a], name: "F", anchor: c)
        #expect(titles(g.pages[0]) == ["B", "F"])
        #expect(g.folder(folderID!)?.apps.map(\.name) == ["A", "C"])

        let b = g.pages[0].items[0].id
        let outer = g.group([b, folderID!], name: "G", anchor: b)
        #expect(g.pages[0].items.count == 1)
        #expect(g.folder(outer!)?.apps.map(\.name) == ["B", "A", "C"])
    }

    @Test func removingLastAppFromFolderDeletesFolder() {
        var g = grid([["A", "B"]])
        let fid = g.group(g.pages[0].items.map(\.id), name: "F")!
        let apps = g.folder(fid)!.apps
        g.move([apps[0].id], toPage: 0, at: 0)
        #expect(g.folder(fid)?.apps.count == 1)
        g.move([apps[1].id], toPage: 0, at: 0)
        #expect(g.folder(fid) == nil)
        #expect(titles(g.pages[0]) == ["B", "A"])
    }

    @Test func addToFolder() {
        var g = grid([["A", "B", "C"]])
        let fid = g.group([g.pages[0].items[0].id], name: "F")!
        g.addToFolder([g.pages[0].items[2].id], folder: fid)
        #expect(g.folder(fid)?.apps.map(\.name) == ["A", "C"])
        #expect(titles(g.pages[0]) == ["F", "B"])
    }

    @Test func groupWithAnchorInsideAFolder() {
        var g = grid([["A", "B", "C", "D"]], columns: 4)
        let fid = g.group([g.pages[0].items[0].id, g.pages[0].items[1].id], name: "F")!
        let b = g.folder(fid)!.apps[1].id
        let d = g.pages[0].items[2].id
        let new = g.group([d, b], name: "G", anchor: b)
        #expect(titles(g.pages[0]) == ["G", "F", "C"], "the new folder takes the anchor's folder slot")
        #expect(g.folder(fid)?.apps.map(\.name) == ["A"])
        #expect(g.folder(new!)?.apps.map(\.name) == ["B", "D"])
    }

    @Test func groupWithChosenItemsBeforeTheAnchor() {
        var g = grid([["A", "B", "C", "D"]], columns: 4)
        let ids = g.pages[0].items.map(\.id)
        let fid = g.group([ids[0], ids[1], ids[3]], name: "F", anchor: ids[3])
        #expect(titles(g.pages[0]) == ["C", "F"])
        #expect(g.folder(fid!)?.apps.map(\.name) == ["A", "B", "D"])
    }

    @Test func reorderWithinAFolder() {
        var g = grid([["A", "B", "C"]])
        let fid = g.group(g.pages[0].items.map(\.id), name: "F")!
        let a = g.folder(fid)!.apps[0].id
        g.addToFolder([a], folder: fid, at: 2)
        #expect(g.folder(fid)?.apps.map(\.name) == ["B", "C", "A"])
        g.addToFolder([a], folder: fid, at: 0)
        #expect(g.folder(fid)?.apps.map(\.name) == ["A", "B", "C"])
    }

    @Test func addToFolderWithAnAppIDLeavesTheContainingFolderAlone() {
        var g = grid([["A", "B", "C"]])
        let fid = g.group([g.pages[0].items[0].id, g.pages[0].items[1].id], name: "F")!
        let a = g.folder(fid)!.apps[0].id
        g.addToFolder([g.pages[0].items[1].id], folder: a)
        #expect(g.folder(fid)?.apps.map(\.name) == ["A", "B"])
        #expect(titles(g.pages[0]) == ["F", "C"])
    }

    @Test func insertPastTheLastPageAddsOnlyOnePage() {
        var g = grid([["A"]])
        g.insert([.app(app("X"))], page: 3, at: 0)
        #expect(g.pages.map(titles) == [["A"], ["X"]])
        let b = g.pages[0].items[0].id
        g.move([b], toPage: 5, at: 0)
        #expect(g.pages.map(titles) == [[], ["X"], ["A"]])
    }

    @Test func insertOnANegativePageUsesTheFirst() {
        var g = grid([["A"]])
        g.insert([.app(app("X"))], page: -1, at: 0)
        #expect(g.pages.map(titles) == [["X", "A"]])
    }

    @Test func removeRemembersKeys() {
        var g = grid([["A", "B"]])
        g.remove([g.pages[0].items[0].id])
        #expect(g.removedBundleIDs == ["com.test.a"])
        #expect(titles(g.pages[0]) == ["B"])
    }

    @Test func resizeReflows() {
        var g = grid([["A", "B", "C"], ["D", "E"]])
        #expect(g.pageCountAfterResize(rows: 1, columns: 2) == 3)
        g.resize(rows: 1, columns: 2)
        #expect(g.pages.map(titles) == [["A", "B"], ["C", "D"], ["E"]])
        // Growing keeps every page as it is: nothing has to move.
        #expect(g.pageCountAfterResize(rows: 2, columns: 3) == 3)
        g.resize(rows: 2, columns: 3)
        #expect(g.pages.map(titles) == [["A", "B"], ["C", "D"], ["E"]])
        #expect(g.rows == 2 && g.columns == 3)
    }

    @Test func resizeKeepsPagesThatStillFit() {
        var g = grid([["A", "B"], ["C"]], columns: 4)
        g.setPageTitle(0, "Work")
        g.setPageTitle(1, "Games")
        #expect(!g.pagesDiffer(from: g.resized(rows: 2, columns: 2)), "same capacity")
        #expect(!g.pagesDiffer(from: g.resized(rows: 1, columns: 2)), "smaller, but every page fits")
        g.resize(rows: 1, columns: 2)
        #expect(g.pages.map(titles) == [["A", "B"], ["C"]])
        #expect(g.pages.map(\.title) == ["Work", "Games"])
    }

    @Test func resizeKeepsEmptyPagesWhereTheyWere() {
        var g = grid([["A", "B", "C"], [], ["D"], []])
        g.setPageTitle(1, "Later")
        g.setPageTitle(3, "Spare")
        let spare = g.pages[1].id
        g.resize(rows: 1, columns: 2)
        #expect(g.pages.map(titles) == [["A", "B"], ["C"], [], ["D"], []])
        #expect(g.pages.map(\.title) == [nil, nil, "Later", nil, "Spare"])
        #expect(g.pages[2].id == spare)
    }

    @Test func resizeKeepsLeadingPageIdentity() {
        var g = grid([["A", "B"], ["C"], ["D"]])
        g.setPageTitle(0, "First")
        g.setPageTitle(2, "Third")
        let first = g.pages[0].id
        g.resize(rows: 1, columns: 1)
        #expect(g.pages.map(titles) == [["A"], ["B"], ["C"], ["D"]])
        #expect(g.pages[0].id == first && g.pages[0].title == "First")
        #expect(g.pages[3].title == "Third", "with D, the third page's first item")
    }

    /// A page that re-flows into another one takes the apps awaiting return to it along: one
    /// comes back where that page's items went, not in the first free slot.
    @Test func resizeKeepsAnAppAwaitingReturnWithItsPagesItems() {
        var g = grid([["A", "B", "C", "D", "E"], ["F"], ["X", "G"]], columns: 5)
        let x = g.pages[2].items[0].app!
        g.recentlyPruned = [PrunedApp(app: x, prunedAt: Date(), pageID: g.pages[2].id, index: 0)]
        g.pages[2].items.remove(at: 0)
        g.resize(rows: 1, columns: 4)
        #expect(g.pages.map(titles) == [["A", "B", "C", "D"], ["E", "F", "G"]])
        #expect(g.recentlyPruned.first?.pageID == g.pages[1].id)
        #expect(g.recentlyPruned.first?.index == 2)
        let installed = ["A", "B", "C", "D", "E", "F", "G", "X"].map { InstalledApp(app($0)) }
        _ = Reconciler.reconcile(&g, installed: installed, autoAdd: false, pathExists: { _ in true })
        #expect(g.pages.map(titles) == [["A", "B", "C", "D"], ["E", "F", "X", "G"]])
    }

    @Test func resizeTitlesFollowTheirPagesFirstItem() {
        var g = grid([["A", "B"], ["C", "D", "E"], ["F"]], columns: 5)
        g.setPageTitle(1, "Games")
        g.setPageTitle(2, "Tools")
        #expect(g.pagesDiffer(from: g.resized(rows: 1, columns: 2)))
        g.resize(rows: 1, columns: 2)
        #expect(g.pages.map(titles) == [["A", "B"], ["C", "D"], ["E", "F"]])
        #expect(g.pages.map(\.title) == [nil, "Games", "Games"], "E, from the Games page, starts the last one")
        g.resize(rows: 1, columns: 3)
        #expect(g.pages.map(\.title) == [nil, "Games", "Games"], "every page still fits, so none moves")
        #expect(!g.pagesDiffer(from: g.resized(rows: 3, columns: 1)), "same capacity, nothing moves")

        // Shrinking spills full pages onto the next ones; titles still go by where items came from.
        var big = grid([["A", "B", "C", "D"], ["E"], ["F", "G"]], columns: 4)
        big.setPageTitle(0, "One")
        big.setPageTitle(1, "Two")
        big.setPageTitle(2, "Three")
        big.resize(rows: 1, columns: 2)
        #expect(big.pages.map(titles) == [["A", "B"], ["C", "D"], ["E", "F"], ["G"]])
        #expect(big.pages.map(\.title) == ["One", "One", "Two", "Three"])
    }
}
