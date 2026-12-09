import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct SelectionTests {
    func ids(_ state: AppState) -> [String: UUID] {
        Dictionary(uniqueKeysWithValues: state.grid.allApps.map { ($0.name, $0.id) })
    }

    func selected(_ state: AppState) -> [String] {
        state.grid.allApps.filter { state.selection.contains($0.id) }.map(\.name)
    }

    @Test func shiftClickRangeStartsAtTheLastClickAndCanShrink() {
        let state = makeState(["A", "B", "C", "D", "E", "F"])
        let id = ids(state)
        state.toggleSelection(id["E"]!)
        state.extendSelection(to: id["B"]!)
        #expect(selected(state) == ["B", "C", "D", "E"])
        state.extendSelection(to: id["D"]!)
        #expect(selected(state) == ["D", "E"], "the next shift-click replaces the previous range")
    }

    @Test func shiftClickKeepsItemsSelectedOtherwise() {
        let state = makeState(["A", "B", "C", "D", "E", "F"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["E"]!)
        state.extendSelection(to: id["C"]!)
        #expect(selected(state) == ["A", "C", "D", "E"])
        state.extendSelection(to: id["F"]!)
        #expect(selected(state) == ["A", "E", "F"])
    }

    @Test func shiftClickOnAnotherPageEstablishesANewAnchor() {
        let state = makeState(["A", "B", "C", "D", "E", "F"])
        let id = ids(state)
        state.apply { g in
            let items = g.pages[0].items
            g.pages = [Page(items: Array(items.prefix(2))), Page(items: Array(items.dropFirst(2)))]
        }
        state.toggleSelection(id["A"]!)
        state.goToPage(1)
        state.extendSelection(to: id["C"]!)
        state.extendSelection(to: id["E"]!)
        #expect(selected(state) == ["A", "C", "D", "E"])
        state.extendSelection(to: id["D"]!)
        #expect(selected(state) == ["A", "C", "D"], "the range shrinks towards C, its new anchor")
    }

    @Test func shiftClickOnAnotherPageKeepsThePreviousPagesRange() {
        let state = makeState(["A", "B", "C", "D", "E", "F"])
        let id = ids(state)
        state.apply { g in
            let items = g.pages[0].items
            g.pages = [Page(items: Array(items.prefix(2))), Page(items: Array(items.dropFirst(2)))]
        }
        state.toggleSelection(id["A"]!)
        state.extendSelection(to: id["B"]!)
        state.goToPage(1)
        state.extendSelection(to: id["C"]!)
        state.extendSelection(to: id["E"]!)
        #expect(selected(state) == ["A", "B", "C", "D", "E"])
        state.extendSelection(to: id["D"]!)
        #expect(selected(state) == ["A", "B", "C", "D"], "only the current page's range shrinks")
    }

    @Test func closingAFolderDropsTheAppsSelectedInsideIt() {
        let state = makeState(["A", "B", "C", "D"])
        let id = ids(state)
        state.apply { _ = $0.group([id["A"]!, id["B"]!], name: "F") }
        let folder = try! #require(state.grid.pages[0].items.first { $0.folder != nil })
        state.toggleSelection(id["D"]!)
        state.openFolder(folder.id)
        state.toggleSelection(id["A"]!)
        state.closeFolder(restoringFocus: true)
        #expect(selected(state) == ["D"], "out of sight, ⌫ or Group would act on it unseen")
    }

    @Test(arguments: [false, true])
    func leavingAFolderThroughSearchDropsItsHiddenSelection(revealResult: Bool) throws {
        let state = makeState(["A", "B", "C", "D"])
        let id = ids(state)
        state.apply { _ = $0.group([id["A"]!, id["B"]!], name: "F") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        state.toggleSelection(id["D"]!)
        state.openFolder(folder.id)
        state.toggleSelection(id["A"]!)
        state.folderBeforeSearch = (folder.id, 0)
        state.openFolderID = nil
        state.query = "C"

        if revealResult {
            state.reveal(try #require(state.grid.item(id["C"]!)?.app))
        } else {
            state.query = "" // As with a direct page jump.
        }

        #expect(state.openFolder == nil)
        #expect(selected(state) == ["D"], "leaving search must drop selections inside the folder left behind")
        state.remove(state.orderedSelection)
        #expect(state.grid.item(id["A"]!) != nil, "Delete must not remove the hidden folder selection")
    }

    @Test(arguments: [false, true])
    func endingSearchBackInItsFolderKeepsTheSelection(layoutChanged: Bool) throws {
        let state = makeState(["A", "B", "C"])
        let id = ids(state)
        state.apply { _ = $0.group([id["A"]!, id["B"]!], name: "F") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        state.openFolder(folder.id)
        state.toggleSelection(id["A"]!)
        state.folderBeforeSearch = (folder.id, 0)
        state.openFolderID = nil
        state.query = "C"
        if layoutChanged { state.apply { $0.rename(id["C"]!, to: "Changed") } }

        state.endSearch()

        #expect(state.openFolderID == folder.id)
        #expect(selected(state) == ["A"])
    }

    /// Removing the open folder's apps empties its page too: the view goes back a page, with
    /// focus on its last item, as when the page shown goes with no folder open.
    @Test func removingAnOpenFoldersPageFocusesTheLastItemBefore() throws {
        let state = makeState()
        let ref = { (n: String) in AppRef(bundleID: "com.test.\(n)", path: "/Applications/\(n).app", name: n) }
        let members = ["F1", "F2", "F3", "F4", "F5"].map(ref)
        let folder = Folder(name: "F", apps: members)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: ["A", "B", "C", "D", "E"].map { .app(ref($0)) }), Page(items: [.folder(folder)])]))
        state.goToPage(1)
        state.openFolder(folder.id)
        state.focusIndex = 3

        state.remove(members.map(\.id))

        #expect(state.grid.pages.count == 1)
        #expect(state.openFolderID == nil)
        #expect(state.currentPage == 0)
        #expect(state.focusIndex == 4, "the last item, not the folder's fourth item's number")
    }

    @Test func revealingAResultInTheFolderTheSearchStartedInKeepsItsSelection() throws {
        let state = makeState(["A", "B", "C"])
        let id = ids(state)
        state.editing = true
        state.apply { _ = $0.group([id["A"]!, id["B"]!], name: "F") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        state.openFolder(folder.id)
        state.toggleSelection(id["A"]!)
        state.folderBeforeSearch = (folder.id, 0)
        state.openFolderID = nil
        state.query = "B"

        state.reveal(try #require(state.grid.item(id["B"]!)?.app))

        #expect(state.openFolderID == folder.id)
        #expect(state.focusIndex == 1)
        #expect(selected(state) == ["A"], "as when the search is closed: the folder is in sight again")
    }

    @Test func movingAnUnselectedItemToAPageKeepsTheSelection() {
        let state = makeState(["A", "B", "C", "D"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["B"]!)
        state.moveToPage([id["D"]!], pageID: nil)
        #expect(state.grid.pages.map { $0.items.map(\.title) } == [["A", "B", "C"], ["D"]])
        #expect(selected(state) == ["A", "B"])

        state.moveToPage([id["A"]!], pageID: state.grid.pages[1].id)
        #expect(selected(state) == [], "a selected item moved: the selection is done with")
    }

    @Test func shiftClickAfterSelectAllExtendsInsteadOfDroppingAnOldRange() {
        let state = makeState((0..<10).map { "X\($0)" })
        let id = ids(state)
        state.toggleSelection(id["X2"]!)
        state.extendSelection(to: id["X6"]!)
        state.selectAll()
        state.extendSelection(to: id["X4"]!)
        #expect(selected(state).count == 10)
    }

    @Test func anEmptyPageHasNoFocus() {
        let state = makeState(["A", "B"])
        state.focusIndex = 1
        state.apply { _ = $0.addPage() }
        state.goToPage(1)
        #expect(state.focusIndex == nil, "nothing to focus, so ⌃Return opens the page's own menu")
        state.goToPage(0)
        state.focusIndex = 1
        state.clampFocus()
        #expect(state.focusIndex == 1)
    }

    @Test func openingAFolderFromAnOldMenuFollowsItsCurrentPage() throws {
        let state = makeState(["A", "B"])
        state.apply { _ = $0.group([$0.allApps[0].id], name: "F") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        let menu = MenuEntry.item(.folder(folder), state: state)
        state.apply { g in
            let destination = g.addPage()
            g.move([folder.id], toPage: destination, at: 0)
        }
        #expect(state.currentPage == 0)
        guard case .action(let open) = menu[0].kind else {
            Issue.record("expected Open Folder menu action")
            return
        }

        open()

        #expect(state.currentPage == 1)
        #expect(state.openFolderID == folder.id)
        state.closeFolder(restoringFocus: true)
        #expect(state.focusIndex == 0)
    }

    @Test func aSelectionOnOtherPagesIsCounted() {
        let state = makeState(["A", "B", "C"])
        state.apply { $0.pages = [Page(items: Array($0.pages[0].items.prefix(2))), Page(items: Array($0.pages[0].items.suffix(1)))] }
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["B"]!)
        #expect(state.selectionOutOfView == 0)
        state.goToPage(1)
        #expect(state.selectionOutOfView == 2)
        state.toggleSelection(id["C"]!)
        #expect(state.selectionOutOfView == 2)
    }

    @Test func aSelectionOnOtherFolderPagesIsCounted() {
        let state = makeState()
        let refs = (1...5).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 3, columns: 2, pages: [Page(items: [.folder(folder)])]))
        state.openFolder(folder.id) // Four apps on the first folder page.
        state.toggleSelection(refs[0].id)
        #expect(state.selectionOutOfView == 0)

        state.flipPage(1)
        #expect(state.selectionOutOfView == 1, "Remove must count selections hidden on another folder page")
        state.toggleSelection(refs[4].id)
        #expect(state.selectionOutOfView == 1)
        state.flipPage(-1)
        #expect(state.selectionOutOfView == 1)
    }

    @Test func removingOneItemNamesIt() {
        let state = makeState(["Safari", "Mail"])
        state.remove([ids(state)["Mail"]!])
        #expect(state.toast == "Removed Mail — ⌘Z to undo")
    }

    @Test func clearingTheSelectionForgetsTheAnchor() {
        let state = makeState(["A", "B", "C", "D"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.selection.removeAll()
        state.extendSelection(to: id["C"]!)
        #expect(selected(state) == ["C"])
    }

    @Test func selectedAppsAreListedOnce() {
        let state = makeState(["A", "B", "C"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["C"]!)
        #expect(state.orderedSelection == [id["A"]!, id["C"]!])
        #expect(state.targets(for: id["A"]!).count == 2, "the drag badge counts these")
    }

    @Test func movingToAFullPageKeepsTheItemsOnIt() {
        let state = makeState((1...36).map { "App\($0)" })
        state.apply { $0.normalize() } // 35 on the first page, one on the next
        let last = state.grid.pages[1].items[0].id
        state.moveToPage([last], page: 0)
        #expect(state.grid.pages[0].items.last?.id == last)
        #expect(state.grid.pages[1].items.map(\.title) == ["App35"], "the item it displaced")
    }

    @Test func pageTargetsFollowThePageNotItsPlace() {
        let state = makeState(["A", "B", "C"])
        state.apply { g in
            g.pages = g.allApps.map { Page(items: [.app($0)]) }
        }
        state.beginPageTitleEdit(2)
        let menuPage = state.grid.pages[2].id
        let a = state.grid.pages[0].items[0].id
        state.apply { $0.pages.remove(at: 1) } // as a rescan can, with the edit and a menu open
        state.commitTextEdit("Late")
        #expect(state.grid.pages.map(\.title) == [nil, "Late"], "the page it was opened for")

        state.apply { $0.pages.remove(at: 1) }
        state.moveToPage([a], pageID: menuPage)
        #expect(state.grid.pages.map { $0.items.map(\.title) } == [["A"]], "that page is gone: nothing moves")
        state.moveToPage([a], pageID: nil)
        #expect(state.grid.pages.map { $0.items.map(\.title) } == [["A"]], "onto a new page, emptying the old")
    }

    @Test func groupingNeedsTwoItems() {
        let state = makeState(["A", "B"])
        state.toggleSelection(ids(state)["A"]!)
        state.groupSelection()
        #expect(state.grid.pages[0].items.allSatisfy { $0.folder == nil })
    }

    @Test func groupingWithTheKeyboardMakesTheFolderOnThePageShown() {
        let state = makeState(["A", "B", "C", "D"])
        state.apply { $0.pages = [Page(items: Array($0.pages[0].items.prefix(2))), Page(items: Array($0.pages[0].items.suffix(2)))] }
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.goToPage(1)
        state.toggleSelection(id["C"]!)
        state.toggleSelection(id["D"]!)
        state.groupSelection()
        #expect(state.grid.pages[1].items.first?.folder?.apps.map(\.name) == ["A", "C", "D"])
        #expect(state.currentPage == 1 && state.openFolderID == state.grid.pages[1].items.first?.id)
    }

    @Test func groupingTheLastItemOfAnotherPageRemovesThatPage() {
        let state = makeState(["A", "B", "C"])
        state.apply { $0.pages = [Page(items: Array($0.pages[0].items.prefix(1))), Page(items: Array($0.pages[0].items.suffix(2)))] }
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.goToPage(1)
        state.toggleSelection(id["B"]!)
        state.groupSelection()
        #expect(state.grid.pages.count == 1, "no blank page where A was")
        #expect(state.grid.pages[0].items.map(\.title).contains("C"))
        #expect(state.currentPage == 0 && state.openFolderID == state.grid.pages[0].items.first { $0.folder != nil }?.id)
    }

    @Test func removingAFolderSaysHowManyAppsLeave() {
        let state = makeState(["A", "B", "C"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["B"]!)
        state.groupSelection()
        let folder = state.grid.pages[0].items.first { $0.folder != nil }!.id
        state.remove([folder])
        #expect(state.toast == "Removed 2 apps — ⌘Z to undo")
    }

    @Test func emptyingThePageShownGoesBackAPageAsDeletingItDoes() {
        let state = makeState()
        let pages = [["A", "B"], ["C", "D"], ["E", "F"]].map { Page(items: $0.map { .app(installed($0).makeRef()) }) }
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: pages))
        state.currentPage = 1
        state.focusIndex = 1
        state.remove(state.currentItems.map(\.id))
        #expect(state.currentPage == 0)
        #expect(state.currentItems.map(\.title) == ["A", "B"])
        #expect(state.focusIndex == 1, "on the last item of the page shown now")
    }

    @Test func appsSelectedInsideASelectedFolderAreCountedOnce() {
        let state = makeState(["A", "B", "C"])
        let id = ids(state)
        state.toggleSelection(id["A"]!)
        state.toggleSelection(id["B"]!)
        state.groupSelection()
        let folder = state.grid.pages[0].items.first { $0.folder != nil }!.id
        state.remove([folder, id["A"]!, id["B"]!, id["C"]!])
        #expect(state.toast == "Removed 3 apps — ⌘Z to undo")
    }
}
