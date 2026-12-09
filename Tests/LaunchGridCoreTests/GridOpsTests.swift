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

    @Test func sortPageWithFolderPlacement() {
        var g = grid([["c", "B", "a"]])
        let fid = g.group([g.pages[0].items[0].id], name: "Z")!
        g.sortPage(0, folders: .first)
        #expect(titles(g.pages[0]) == ["Z", "a", "B"])
        g.sortPage(0, folders: .last)
        #expect(titles(g.pages[0]) == ["a", "B", "Z"])
        g.sortPage(0, folders: .mixed)
        #expect(titles(g.pages[0]) == ["a", "B", "Z"])
        _ = fid
    }

    @Test func sortEverythingReflows() {
        var g = grid([["E", "A"], ["D", "C", "B"], []])
        g.sortEverything()
        #expect(g.pages.map(titles) == [["A", "B", "C"], ["D", "E"]])
    }

    @Test func sortEverythingClearsPageTitles() {
        var g = grid([["E", "A"], ["D", "C", "B"], []])
        g.pages[0].title = "Work"
        g.pages[1].title = "Play"
        let ids = g.pages.map(\.id)
        g.sortEverything()
        #expect(g.pages.map(titles) == [["A", "B", "C"], ["D", "E"]])
        #expect(g.pages.map(\.title) == [nil, nil], "the titles named what the pages held before")
        #expect(g.pages.map(\.id) == Array(ids.prefix(2)))
    }

    @Test func sortEverythingByColourRunsThroughTheSpectrumThenGrey() {
        // Hues by name: a red just below 1 starts the run, beside a red just above 0.
        let hues: [String: Double] = ["Blue": 0.6, "Red": 0.99, "Orange": 0.08, "Scarlet": 0.01, "Green": 0.33, "Purple": 0.8]
        var g = grid([["Zinc", "Blue", "Red"], ["Orange", "Ash", "Green"], ["Purple", "Scarlet"]])
        g.pages[0].title = "Work"
        let ids = g.pages.map(\.id)
        g.sortEverythingByColour { hues[$0.title] }
        #expect(g.pages.map(titles) == [["Red", "Scarlet", "Orange"], ["Green", "Blue", "Purple"], ["Ash", "Zinc"]])
        #expect(g.pages.map(\.title) == [nil, nil, nil])
        #expect(g.pages.map(\.id) == ids)
    }

    @Test func sortByColourPlacesFoldersLikeSortByName() {
        let hues: [String: Double] = ["A": 0.6, "B": 0.1, "F": 0.3, "G": 0.05]
        let make = { () -> Grid in
            Grid(rows: 1, columns: 6, pages: [Page(items: [
                .folder(Folder(name: "F", items: [.app(app("A"))])), .app(app("B")), .app(app("X")),
                .folder(Folder(name: "G", items: [.app(app("Y"))])),
            ])])
        }
        for (placement, expected) in [(FolderPlacement.first, ["G", "F", "B", "X"]), (.last, ["B", "X", "G", "F"]), (.mixed, ["G", "B", "F", "X"])] {
            var g = make()
            g.sortEverythingByColour(folders: placement) { hues[$0.title] }
            #expect(titles(g.pages[0]) == expected, "\(placement)")
        }
    }

    @Test func renameAndResetName() {
        var g = grid([["A"]])
        let id = g.pages[0].items[0].id
        g.rename(id, to: "Alpha")
        #expect(g.item(id)?.title == "Alpha")
        g.rename(id, to: "  ")
        #expect(g.item(id)?.app?.displayName == nil)
    }

    @Test func deletePageMovesItemsToPrevious() {
        var g = grid([["A"], ["B", "C"]])
        g.deletePage(1)
        #expect(g.pages.map(titles) == [["A", "B", "C"]])
    }

    @Test func deletingTheFirstPageMovesItsItemsToTheStartOfTheNext() {
        var g = grid([["A", "B"], ["C", "D"]])
        g.deletePage(0)
        #expect(g.pages.map(titles) == [["A", "B", "C"], ["D"]])
    }

    @Test func deletingAPageKeepsLeftoversOffTheNextTitledPage() {
        var g = grid([["A", "B"], ["C"], ["D", "E"]], columns: 2)
        g.pages[0].title = "T1"
        g.pages[2].title = "T3"
        g.deletePage(1)
        #expect(g.pages.map(titles) == [["A", "B"], ["C"], ["D", "E"]])
        #expect(g.pages.map(\.title) == ["T1", nil, "T3"])

        var h = grid([["A", "B"], ["C"], ["D"]], columns: 2)
        h.deletePage(1)
        #expect(h.pages.map(titles) == [["A", "B"], ["C", "D"]], "an untitled page with room takes them")
    }

    @Test func deletingTheFirstPageKeepsTheNextTitledPagesOwnItems() {
        var g = grid([["A", "B", "C"], ["W1", "W2", "W3"]], columns: 4)
        g.pages[1].title = "Work"
        g.deletePage(0)
        #expect(g.pages.map(titles) == [["A", "B"], ["C", "W1", "W2", "W3"]])
        #expect(g.pages.map(\.title) == [nil, "Work"])

        var h = grid([["A"], ["W1", "W2"]], columns: 4)
        h.pages[1].title = "Work"
        h.deletePage(0)
        #expect(h.pages.map(titles) == [["A", "W1", "W2"]], "with room, the items join it")
    }

    @Test func deletingTheFirstPageKeepsAnAppAwaitingReturnBesideItsNeighbours() {
        var g = grid([["A", "B", "C"], ["W1", "W2", "W3", "W4"]], columns: 4)
        g.pages[1].title = "Work"
        let ids = g.pages[0].items.map(\.id)
        var pruned = PrunedApp(app: g.pages[0].items[1].app!, prunedAt: Date(), pageID: g.pages[0].id, index: 1)
        pruned.before = [ids[0]]
        g.pages[0].items.remove(at: 1)
        g.recentlyPruned = [pruned]
        g.deletePage(0)
        #expect(g.pages.map(titles) == [["A", "C"], ["W1", "W2", "W3", "W4"]])
        #expect(g.recentlyPruned.first?.pageID == g.pages[0].id)
        #expect(g.recentlyPruned.first?.index == 1)
    }

    @Test func resizingStopsAtASizeThatStillLoads() {
        var g = grid([["A"]])
        g.resize(rows: 60, columns: 7)
        #expect(g.rows == Grid.maxDimension)
        #expect(g.columns == 7)
    }

    @Test func ungroupInPlace() {
        var g = grid([["A", "B", "C"]])
        let fid = g.group([g.pages[0].items[1].id, g.pages[0].items[2].id], name: "F")!
        g.ungroup(fid)
        #expect(titles(g.pages[0]) == ["A", "B", "C"])
    }

    @Test func ungroupOnAFullPageSpillsOntoTheNext() {
        var g = grid([["A", "B", "C"], ["X"]])
        let fid = g.group([g.pages[0].items[0].id, g.pages[0].items[1].id], name: "F")!
        g.insert([.app(app("D"))], page: 0, at: 2)
        #expect(g.pages.map(titles) == [["F", "C", "D"], ["X"]])
        g.ungroup(fid)
        #expect(g.pages.map(titles) == [["A", "B", "C"], ["D", "X"]])
    }

    @Test func deletingTheOnlyPageKeepsItsItems() {
        var g = grid([["A", "B"]])
        g.pages[0].title = "Work"
        g.deletePage(0)
        #expect(g.pages.map(titles) == [["A", "B"]])
        #expect(g.pages[0].title == nil)
        g.deletePage(5)
        #expect(g.pages.count == 1)
    }

    @Test func addPageAndSetPageTitle() {
        var g = grid([["A"], ["B"]])
        #expect(g.addPage() == 2)
        #expect(g.addPage(after: 0, title: "New") == 1)
        #expect(g.pages.map(titles) == [["A"], [], ["B"], []])
        #expect(g.pages[1].title == "New")
        #expect(g.addPage(after: -5) == 0, "a negative index means the start")
        #expect(g.addPage(after: 99) == g.pages.count - 1)

        g.setPageTitle(0, "  Games  ")
        #expect(g.pages[0].title == "Games")
        g.setPageTitle(0, " ")
        #expect(g.pages[0].title == nil)
        g.setPageTitle(2, nil)
        #expect(g.pages[2].title == nil)
        g.setPageTitle(99, "Nope")
        #expect(!g.pages.contains { $0.title == "Nope" })
    }

    @Test func gridSizeStaysPositive() {
        var g = grid([["A"]])
        g.rows = 0
        g.columns = -2
        #expect(g.rows == 1 && g.columns == 1)
        g.resize(rows: 0, columns: 0)
        #expect(g.capacity == 1)
        #expect(Grid(rows: 0, columns: -1).capacity == 1)
    }

    @Test func appendToFirstFree() {
        var g = grid([["A", "B", "C"], ["D"]])
        g.appendToFirstFree([.app(app("X")), .app(app("Y")), .app(app("Z"))])
        #expect(g.pages.map(titles) == [["A", "B", "C"], ["D", "X", "Y"], ["Z"]])
    }
}

@Suite struct FollowMovesTests {
    @Test func movingAScanFolderUpdatesItsAppsAndExclusions() {
        let root = "/Users/x/Tools", destination = "/Users/x/Utilities"
        let a = AppRef(bundleID: "com.test.a", path: root + "/A.app")
        let b = AppRef(bundleID: "com.test.b", path: root + "/Nested/B.app")
        let c = AppRef(bundleID: "com.test.c", path: root + "/C.app")
        let neighbour = AppRef(bundleID: "com.test.other", path: root + "-Other/D.app")
        var g = Grid(pages: [Page(items: [.app(a), .folder(Folder(name: "F", apps: [b])), .app(neighbour)])],
                     removedBundleIDs: [root + "/Excluded.app", "com.test.excluded"])
        g.recentlyPruned = [PrunedApp(app: c, prunedAt: Date(), pageID: g.pages[0].id, index: 2)]

        g.followMoves([root: destination])

        #expect(g.allApps.map(\.path) == [destination + "/A.app", destination + "/Nested/B.app", neighbour.path])
        #expect(g.allApps.map(\.id) == [a.id, b.id, neighbour.id])
        #expect(g.recentlyPruned.first?.app.path == destination + "/C.app")
        #expect(g.removedBundleIDs == [destination + "/Excluded.app", "com.test.excluded"])
    }

    @Test func folderMovesUseTheMostSpecificOriginalPathOnce() {
        let root = "/Users/x/Tools"
        let paths = [root + "/A.app", root + "/Nested/B.app", root + "/Nested/C.app"]
        var g = Grid(pages: [Page(items: paths.map { .app(AppRef(bundleID: nil, path: $0)) })])
        g.followMoves([root: "/Users/x/New", root + "/Nested": "/Users/x/Separate",
                       paths[2]: "/Users/x/Chosen.app", "/Users/x/New": "/Users/x/Elsewhere"])
        #expect(g.allApps.map(\.path) == ["/Users/x/New/A.app", "/Users/x/Separate/B.app", "/Users/x/Chosen.app"])
    }

    @Test func filesActionsOpenFollowTheirMovesOnPagesAndOffThem() {
        let shown = Action(name: "Notes", kind: .openFile(path: "/Users/x/Docs/notes.txt", appPath: "/Users/x/Apps/Editor.app"))
        let hidden = Action(name: "Plan", kind: .openFile(path: "/Users/x/plan.md", appPath: nil), showsOnGrid: false)
        let link = Action(name: "Link", kind: .openURL(template: "file:///Users/x/Docs/notes.txt"))
        var g = Grid(pages: [Page(items: [.action(shown), .action(link)])], hiddenActions: [hidden])
        g.followMoves(["/Users/x/Docs": "/Users/x/Archive", "/Users/x/Apps/Editor.app": "/Applications/Editor.app",
                       "/Users/x/plan.md": "/Users/x/Old/plan.md"])
        #expect(g.allActions.map(\.kind) == [
            .openFile(path: "/Users/x/Archive/notes.txt", appPath: "/Applications/Editor.app"),
            link.kind, // a link is the person's text, not a bookmarked file
            .openFile(path: "/Users/x/Old/plan.md", appPath: nil),
        ])
        #expect(g.allActions.map(\.id) == [shown.id, link.id, hidden.id])
    }

    @Test func actionPicturesFollowTheirMovesForEveryKindOfAction() {
        let file = Action(name: "Notes", icon: .image(path: "/Users/x/Pics/notes.png"),
                          kind: .openFile(path: "/Users/x/Docs/notes.txt", appPath: nil))
        let link = Action(name: "Link", icon: .image(path: "/Users/x/Pics/link.png"),
                          kind: .openURL(template: "https://example.com"))
        let hidden = Action(name: "Hidden", icon: .image(path: "/Users/x/Pics/hidden.png"),
                            kind: .openURL(template: "https://example.com"), showsOnGrid: false)
        let symbol = Action(name: "Symbol", icon: .symbol("star"), kind: .openURL(template: "https://example.com"))
        var g = Grid(pages: [Page(items: [.action(file), .folder(Folder(name: "F", items: [.action(link)])), .action(symbol)])],
                     hiddenActions: [hidden])
        g.followMoves(["/Users/x/Pics": "/Users/x/Pictures"])
        #expect(g.allActions.map(\.icon) == [
            .image(path: "/Users/x/Pictures/notes.png"),
            .image(path: "/Users/x/Pictures/link.png"),
            .symbol("star"),
            .image(path: "/Users/x/Pictures/hidden.png"),
        ])
        #expect(g.allActions.first?.kind == file.kind)
    }

    @Test func exclusionsFollowMovesWithoutChangingBundleIDs() {
        let a = "/Applications/A.app", b = "/Applications/B.app"
        var g = Grid(removedBundleIDs: [a, b, "com.test.excluded"])
        g.followMoves([a: b, b: "/Applications/C.app"])
        #expect(g.removedBundleIDs == [b, "/Applications/C.app", "com.test.excluded"],
                "each original path moves once, including when destinations overlap")
    }

    @Test func appsOnPagesInFoldersAndRecentlyPrunedFollowTheirMoves() {
        let (a, b, c, d) = (app("A"), app("B"), app("C"), app("D"))
        var g = Grid(pages: [Page(items: [.app(a), .folder(Folder(name: "F", apps: [b, c]))])])
        g.recentlyPruned = [PrunedApp(app: d, prunedAt: Date(), pageID: g.pages[0].id, index: 2)]
        let moves = [a.path: "/Users/x/A.app", c.path: "/Volumes/X/C.app", d.path: "/Users/x/D.app"]
        g.followMoves(moves)
        #expect(g.allApps.map(\.path) == ["/Users/x/A.app", b.path, "/Volumes/X/C.app"])
        #expect(g.allApps.map(\.id) == [a.id, b.id, c.id], "the same tiles")
        #expect(g.recentlyPruned.map(\.app.path) == ["/Users/x/D.app"])
    }
}
