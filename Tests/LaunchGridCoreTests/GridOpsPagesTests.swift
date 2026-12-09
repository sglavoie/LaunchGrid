import Foundation
import Testing
@testable import LaunchGridCore

extension GridOpsTests {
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
