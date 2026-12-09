import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct PageActionTests {
    @Test func anEmptyPageMenuDoesNotDeleteAPageFilledMeanwhile() throws {
        let state = makeState(["A"])
        state.newPage()
        let menu = MenuEntry.page(state: state)
        let entry = try #require(menu.first { $0.title == "Delete Empty Page" })
        guard case .action(let delete) = entry.kind else {
            Issue.record("expected Delete Empty Page action")
            return
        }
        // Auto-add can fill the page while its context menu is still open.
        state.apply { $0.appendAtEnd([.app(installed("B").makeRef())]) }
        let before = state.grid

        delete()

        #expect(state.grid == before)
    }

    @Test(arguments: ["Delete Empty Page", "Sort This Page", "Edit Page Title…"])
    func aStalePageMenuDoesNotActOnAnotherPage(title: String) throws {
        let state = makeState(["C", "B", "A"])
        state.newPage()
        let page = state.grid.pages[state.currentPage].id
        let menu = MenuEntry.page(state: state)
        let entry = try #require(menu.first { $0.title == title })
        guard case .action(let action) = entry.kind else {
            Issue.record("expected page menu action")
            return
        }
        // A scan can remove the original page while a menu still holds its actions.
        state.apply { $0.pages.removeAll { $0.id == page } }
        let before = state.grid

        action()

        #expect(state.grid == before)
        #expect(state.textEdit == nil)
    }

    @Test func movingTheLastAppOutOfAFolderToItsOwnPageCanBeUndone() {
        let state = makeState()
        let x = installed("X").makeRef()
        let layout = Grid(rows: 1, columns: 3, pages: [Page(items: [
            .folder(Folder(name: "F", apps: [x])),
            .app(installed("A").makeRef()), .app(installed("B").makeRef()),
        ])])
        state.replaceGrid(layout)
        let original = state.grid

        state.moveToPage([x.id], page: 0)
        #expect(state.grid.pages.map { $0.items.map(\.title) } == [["A", "B", "X"]])
        state.undo()
        #expect(state.grid == original)
        state.redo()
        #expect(state.grid.pages.map { $0.items.map(\.title) } == [["A", "B", "X"]])
    }

    @Test func pageActionsClearTheSearchFirst() {
        // Over search results the ⋯ menu would otherwise sort a page nobody can see.
        let state = makeState(["C", "B", "A"])
        state.query = "a"
        state.sortCurrentPage()
        #expect(state.query.isEmpty)
        #expect(state.grid.pages[0].items.map(\.title) == ["A", "B", "C"])
    }

    @Test func aNewPageFromTheMenuClosesTheFolderOverIt() {
        let state = makeState(["A", "B", "C"])
        let a = state.grid.allApps[0].id, b = state.grid.allApps[1].id
        state.toggleSelection(a)
        state.toggleSelection(b)
        state.groupSelection()
        #expect(state.openFolderID != nil)
        state.newPage()
        #expect(state.openFolderID == nil && state.currentPage == 1)
    }

    @Test func sortingEverythingAlwaysSaysHowToUndo() {
        let state = makeState(["C", "B", "A"])
        state.sortEverything()
        #expect(state.toast == "Sorted everything — ⌘Z to undo")
        state.apply { $0.setPageTitle(0, "Work") }
        state.sortEverything()
        #expect(state.toast == "Sorted; page titles were cleared — ⌘Z to undo")
    }

    @Test func aCancelledDragLeavesFocusOnThePageShown() {
        let state = makeState(["A", "B", "C", "D", "E"])
        state.apply { $0.pages = [Page(items: Array($0.pages[0].items.prefix(4))), Page(items: Array($0.pages[0].items.suffix(1)))] }
        state.focusIndex = 3
        state.currentPage = 1 // as an edge flip leaves it
        state.cancelDrag()
        #expect(state.focusIndex == 0)
    }
}

@MainActor @Suite(.tempDir) struct ToastTests {
    @Test func aToastWhileHiddenWaitsForTheNextShow() async throws {
        let state = makeState(["A"])
        state.toastDuration = .milliseconds(100)
        state.showToast("Loaded layout")
        try await Task.sleep(for: .milliseconds(300))
        #expect(state.toast == "Loaded layout", "nobody has seen it yet")
        state.didShow()
        #expect(state.toast == "Loaded layout")
        // Waits longer on a busy machine (other tests share the main actor) rather than fail.
        for _ in 0..<30 where state.toast != nil { try await Task.sleep(for: .milliseconds(100)) }
        #expect(state.toast == nil, "dismissed once seen")
    }
}

@MainActor @Suite(.tempDir) struct SearchCountTests {
    @Test func searchPagesMakeEveryMatchReachable() {
        let names = (1...50).map { "App \($0)" }
        let state = makeState([])
        // "app" also finds Apple Account in System Settings, which isn't what this counts.
        state.prefs.searchSettingsPanes = false
        state.replaceGrid(Grid(rows: 2, columns: 3, pages: [Page(items: names.map {
            .app(AppRef(bundleID: "com.test.\($0)", path: "/Applications/\($0).app", name: $0))
        })]))
        state.query = "app"
        // The first page: the top hit on a row of its own, then one row of three.
        #expect(state.searchResults.count == 4)
        #expect(state.allSearchResults.count == 50)
        #expect(state.searchPageCount == 9)
        var seen = Set<UUID>()
        for page in 0..<state.searchPageCount {
            state.goToSearchPage(page)
            seen.formUnion(state.searchResults.map(\.id))
        }
        #expect(seen == Set(state.allSearchResults.map(\.id)))
        #expect(state.searchResults.count == 4)
        state.query = "app 1"
        #expect(state.searchPage == 0)
        #expect(state.searchResults.first?.title == "App 1")
    }

    @Test func searchKeepsTheFocusedAppWhenAnEarlierMatchIsRemoved() throws {
        let state = makeState([])
        state.replaceGrid(Grid(rows: 1, columns: 2, pages: [Page(items: (1...5).map {
            .app(AppRef(bundleID: "com.test.\($0)", path: "/Applications/App \($0).app", name: "App \($0)"))
        })]))
        state.query = "app"
        state.goToSearchPage(1)
        state.focusIndex = 0
        let focused = try #require(state.searchResults.first)
        let first = try #require(state.allSearchResults.first)
        state.apply { $0.remove([first.id]) }
        #expect(state.searchPage == 0)
        #expect(state.searchResults[try #require(state.focusIndex)].id == focused.id)
    }
}
