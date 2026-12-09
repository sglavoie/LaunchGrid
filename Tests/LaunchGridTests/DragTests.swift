import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct DragTests {
    @Test(arguments: [false, true])
    func draggingAnUnselectedAppOutOfAFolderDoesNotLeaveHiddenSelections(cancelled: Bool) throws {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { $0.group([apps[0].id, apps[1].id], name: "Work") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        state.openFolder(folder.id)
        state.selection = [apps[0].id, apps[2].id]
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 100, y: 100, width: 500, height: 200)
        state.drag.folderPanelFrame = CGRect(x: 80, y: 80, width: 540, height: 240)
        let center = state.iconCenter(1, inFolder: true)
        let start = CGPoint(x: 100 + center.x, y: 100 + center.y)
        let release = CGPoint(x: 0, y: 400)

        state.dragChanged(start: start, location: release)
        #expect(state.drag.ids == [apps[1].id])
        #expect(state.openFolderID == nil)
        if cancelled {
            state.cancelDrag()
            #expect(state.openFolderID == folder.id)
            #expect(state.selection == [apps[0].id, apps[2].id])
        } else {
            state.dragEnded(start: start, location: release, predicted: release)
            #expect(state.grid.locate(apps[1].id)?.folderIndex == nil)
            #expect(state.selection == [apps[2].id])
            state.remove(state.orderedSelection)
            #expect(state.grid.item(apps[0].id) != nil, "Delete must not remove an app inside the closed folder")
        }
    }

    @Test func anAppDraggedOutOfAFolderAndDroppedBackOnItStaysInPlace() throws {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { $0.group([apps[0].id, apps[1].id], name: "Work") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        let before = state.grid
        state.openFolder(folder.id)
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 100, y: 100, width: 500, height: 200)
        state.drag.folderPanelFrame = CGRect(x: 80, y: 80, width: 540, height: 240)
        let center = state.iconCenter(0, inFolder: true)
        let start = CGPoint(x: 100 + center.x, y: 100 + center.y)
        let outside = CGPoint(x: 650, y: 450)
        let onFolder = state.iconCenter(0, inFolder: false)

        state.dragChanged(start: start, location: outside)
        #expect(state.openFolderID == nil, "dragging it out closes the folder")
        state.dragChanged(start: start, location: onFolder)
        #expect(state.drag.candidate == folder.id)
        state.drag.mergeTarget = folder.id
        state.dragEnded(start: start, location: onFolder, predicted: onFolder)
        #expect(state.grid == before, "A stays first in Work, not moved to its end")
        #expect(state.toast == nil)
    }

    @Test func escapeAfterDraggingOutOfAFolderKeepsItsKeyboardFocus() throws {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { $0.group(apps.map(\.id), name: "Work") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        state.openFolder(folder.id)
        state.focusIndex = 1
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 100, y: 100, width: 500, height: 200)
        state.drag.folderPanelFrame = CGRect(x: 80, y: 80, width: 540, height: 240)
        let center = state.iconCenter(2, inFolder: true)
        let start = CGPoint(x: 100 + center.x, y: 100 + center.y)

        state.dragChanged(start: start, location: CGPoint(x: 650, y: 450))
        #expect(state.openFolderID == nil)
        state.cancelDrag()
        #expect(state.openFolderID == folder.id)
        #expect(state.focusIndex == 1)
    }

    @Test func aLateEndFromThePreviousGestureDoesNotDropTheNewDrag() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let first = state.iconCenter(0, inFolder: false)
        let second = state.iconCenter(2, inFolder: false)
        state.dragChanged(start: first, location: first)
        state.dragChanged(start: second, location: second)
        #expect(state.drag.active && state.drag.primary?.title == "C")

        state.dragEnded(start: first, location: first, predicted: first)
        #expect(state.drag.active && state.drag.primary?.title == "C")
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"])

        let release = CGPoint(x: 0, y: second.y)
        state.dragEnded(start: second, location: release, predicted: release)
        #expect(!state.drag.active)
        #expect(state.grid.allApps.map(\.name) == ["C", "A", "B"])
    }

    @Test func aNewGestureAfterAMissingEndLeavesTheTemporaryPage() {
        let state = makeState(["A", "B"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        state.dragChanged(start: start, location: CGPoint(x: 695, y: start.y))
        state.drag.edgeSince = .distantPast
        state.drag.timer?.fire()
        #expect(state.showsVirtualPage)

        // SwiftUI never delivered the first gesture's end. A new background swipe
        // must begin on a real page, even if this swipe is too short to turn it.
        let next = CGPoint(x: 350, y: 250)
        state.dragChanged(start: next, location: next)
        state.dragEnded(start: next, location: next, predicted: next)

        #expect(state.currentPage == 0)
        #expect(state.currentItems.map(\.title) == ["A", "B"])
        #expect(!state.drag.active)
    }

    /// 35 apps on the first page and 5 on the second.
    func twoPages() -> AppState {
        let state = makeState()
        let apps = (1...40).map { GridItem.app(AppRef(bundleID: "com.test.App\($0)", path: "/Applications/App\($0).app", name: "App\($0)")) }
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: Array(apps.prefix(35))), Page(items: Array(apps.dropFirst(35)))]))
        return state
    }

    /// A search with no results focuses nothing; one with results focuses the first.
    @Test func aSearchWithNoResultsFocusesNothing() {
        let state = makeState(["Alpha", "Beta"])
        state.query = "zzzz"
        #expect(state.allSearchResults.isEmpty)
        #expect(state.focusIndex == nil)
        state.query = "Al"
        #expect(state.focusIndex == 0)
    }

    /// A search typed while a mouse pan is held ends the pan: the release doesn't turn the page
    /// behind the results, and focus stays on the result chosen.
    @Test func aSearchStartedMidPanEndsThePan() {
        let state = twoPages()
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = CGPoint(x: 600, y: 490)
        state.dragChanged(start: start, location: CGPoint(x: 500, y: start.y))
        #expect(state.drag.panning)
        state.query = "App"
        state.focusIndex = 20
        let release = CGPoint(x: 100, y: start.y)
        state.dragChanged(start: start, location: release)
        state.dragEnded(start: start, location: release, predicted: release)
        #expect(state.currentPage == 0)
        #expect(state.focusIndex == 20)
        #expect(state.swipeOffset == 0)
        state.query = ""
        #expect(state.currentPage == 0)
    }

    /// A page turned from the keyboard or the wheel while a mouse pan is held ends the pan: the
    /// release doesn't turn the page a second time.
    @Test func aPageTurnedMidPanEndsThePan() {
        let state = makeState()
        let apps = (1...80).map { GridItem.app(AppRef(bundleID: "com.test.App\($0)", path: "/Applications/App\($0).app", name: "App\($0)")) }
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [
            Page(items: Array(apps.prefix(35))), Page(items: Array(apps[35..<70])), Page(items: Array(apps.dropFirst(70))),
        ]))
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = CGPoint(x: 600, y: 490)
        let held = CGPoint(x: 300, y: start.y)
        state.dragChanged(start: start, location: held)
        #expect(state.drag.panning)
        state.flipPage(1)
        #expect(state.currentPage == 1)
        state.dragChanged(start: start, location: held)
        #expect(state.swipeOffset == 0, "the pager doesn't stay pulled on the new page")
        state.dragEnded(start: start, location: held, predicted: held)
        #expect(state.currentPage == 1)
    }

    /// A folder opened while a mouse pan is held ends the pan too: the folder stays on the page
    /// shown.
    @Test func aFolderOpenedMidPanEndsThePan() throws {
        let state = twoPages()
        let folderItem = Folder(name: "F", apps: [AppRef(bundleID: "com.test.X", path: "/Applications/X.app", name: "X"),
                                                  AppRef(bundleID: "com.test.Y", path: "/Applications/Y.app", name: "Y")])
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [
            Page(items: [.folder(folderItem)] + state.grid.pages[0].items.dropFirst()),
            state.grid.pages[1],
        ]))
        let folder = folderItem.id
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = CGPoint(x: 600, y: 490)
        state.dragChanged(start: start, location: CGPoint(x: 500, y: start.y))
        #expect(state.drag.panning)
        state.openFolder(folder)
        let release = CGPoint(x: 100, y: start.y)
        state.dragEnded(start: start, location: release, predicted: release)
        #expect(state.currentPage == 0)
        #expect(state.openFolder?.id == folder)
    }

    @Test func aNewGestureAfterAMissingEndAppliesTheDeferredScan() {
        let state = makeState(["A"])
        state.catalogScanned([installed("A")])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        state.dragChanged(start: start, location: start)
        state.catalogScanned(["A", "B"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["A"])

        let next = CGPoint(x: 350, y: 250)
        state.dragChanged(start: next, location: next)
        #expect(state.grid.allApps.map(\.name) == ["A", "B"], "apply the scan before hit-testing the new gesture")
        state.dragEnded(start: next, location: next, predicted: next)
    }

    @Test func leavingTheGridCancelsAPendingReorderAndEdgeFlip() {
        let state = makeState(["A", "B", "C"])
        let before = state.grid
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        state.dragChanged(start: start, location: CGPoint(x: 320, y: start.y))
        #expect(state.drag.pendingGap == 2)

        let outside = CGPoint(x: 695, y: -100)
        state.dragChanged(start: start, location: outside)
        state.drag.pendingGapSince = .distantPast
        state.drag.edgeSince = .distantPast
        state.drag.timer?.fire()
        #expect(state.drag.gap == 0, "the pointer left before the reorder dwell completed")
        #expect(state.currentPage == 0, "holding above the grid must not turn pages")
        state.dragEnded(start: start, location: outside, predicted: outside)
        #expect(state.grid == before)
    }

    @Test(arguments: [false, true])
    func losingTheGridMeasurementDuringADragKeepsEveryApp(inFolder: Bool) {
        let state = makeState(["A", "B", "C"])
        if inFolder {
            let ids = state.grid.allApps.map(\.id)
            var folderID: UUID?
            state.apply { folderID = $0.group(ids, name: "F") }
            if let folderID { state.openFolder(folderID) }
        }
        let before = state.grid
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 0, y: 0, width: 700, height: 100)
        state.drag.folderPanelFrame = CGRect(x: 0, y: 0, width: 700, height: 150)
        let start = state.iconCenter(0, inFolder: inFolder)
        // Past the last app: a folder of three has three columns across its frame.
        state.dragChanged(start: start, location: CGPoint(x: inFolder ? 650 : 320, y: start.y))
        #expect(state.drag.active)
        #expect(state.drag.pendingGap == 2)
        state.drag.pagerFrame = .zero
        state.drag.folderGridFrame = .zero
        state.dragEnded(start: start, location: .zero, predicted: .zero)
        #expect(state.grid == before)
        #expect(!state.drag.active)
    }

    @Test(arguments: [(-200.0, -200.0, 2), (200.0, 200.0, 0),
                      (-20.0, -400.0, 2), (20.0, 400.0, 0), (20.0, 30.0, 1)])
    func swipingUsesDistanceOrAShortFlick(dx: Double, flick: Double, page: Int) {
        let state = makeState()
        state.replaceGrid(Grid(pages: [Page(), Page(), Page()]))
        state.currentPage = 1
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = CGPoint(x: 350, y: 250)
        let release = CGPoint(x: start.x + dx, y: start.y)
        state.dragChanged(start: start, location: release)
        state.dragEnded(start: start, location: release, predicted: CGPoint(x: start.x + flick, y: start.y))
        #expect(state.currentPage == page)
        #expect(state.swipeOffset == 0)
    }

    @Test(arguments: [-1.0, 1.0])
    func reversingAFlickDoesNotTurnThePageTwice(direction: Double) {
        let state = makeState()
        state.replaceGrid(Grid(pages: [Page(), Page(), Page()]))
        state.currentPage = 1
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = CGPoint(x: 350, y: 250)
        let release = CGPoint(x: start.x + direction * 200, y: start.y)
        // Enough distance to turn a page, but the last motion predicts a flick back.
        let predicted = CGPoint(x: start.x - direction * 400, y: start.y)
        state.dragChanged(start: start, location: release)
        state.dragEnded(start: start, location: release, predicted: predicted)
        #expect(state.currentPage == (direction > 0 ? 0 : 2))
        #expect(state.swipeOffset == 0)
    }

    /// Dragging two of a folder's apps leaves one page where its items filled two: holding at
    /// the edge doesn't flip to an empty page, and the dots show the one page.
    @Test func draggingSeveralFolderAppsCountsThePagesTheyLeave() {
        let state = makeState()
        let perPage = FolderLayout.perPage(Grid(rows: 5, columns: 7))
        let refs = (1...(perPage + 1)).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])]))
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 0, y: 0, width: 700, height: 400)
        state.drag.folderPanelFrame = CGRect(x: 0, y: 0, width: 700, height: 440)
        state.openFolder(folder.id)
        state.editing = true
        state.toggleSelection(refs[0].id)
        state.toggleSelection(refs[1].id)
        #expect(state.shownFolderPageCount == 2)
        let start = state.iconCenter(0, inFolder: true)
        let edge = CGPoint(x: 695, y: start.y)
        state.dragChanged(start: start, location: edge)
        #expect(state.drag.ids.count == 2)
        #expect(state.shownFolderPageCount == 1)
        state.drag.edgeSince = .distantPast
        state.drag.timer?.fire()
        #expect(state.folderPage == 0, "no second page to flip to")
        state.dragEnded(start: start, location: edge, predicted: edge)
        #expect(state.shownFolderPageCount == 2)
    }

    /// Dragging apps from a folder's last page so that only one page is shown: the keyboard
    /// focus left on the page that went doesn't send the view back there after the drop.
    @Test func aDropAfterTheFolderLosesAPageStaysOnThePageShown() {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 0, y: 0, width: 700, height: 400)
        state.drag.folderPanelFrame = CGRect(x: 0, y: 0, width: 700, height: 440)
        state.openFolder(folder.id)
        state.editing = true
        state.toggleSelection(refs[0].id)
        state.toggleSelection(refs[1].id)
        state.flipPage(1)
        state.toggleSelection(refs[28].id)
        state.focusIndex = 29
        let start = state.iconCenter(0, inFolder: true)
        state.dragChanged(start: start, location: CGPoint(x: start.x + 1, y: start.y + 40))
        #expect(state.drag.ids.count == 3)
        #expect(state.folderPage == 0)
        let drop = state.iconCenter(3, inFolder: true)
        state.dragChanged(start: start, location: drop)
        state.dragEnded(start: start, location: drop, predicted: drop)
        #expect(state.folderPage == 0, "the view stays where the apps were dropped")
        #expect((state.focusIndex ?? 99) < FolderLayout.perPage(state.grid))
    }

    @Test func aCancelledDragReturnsToTheFolderPageItStartedOn() {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 0, y: 0, width: 700, height: 400)
        state.drag.folderPanelFrame = CGRect(x: 0, y: 0, width: 700, height: 440)
        state.openFolder(folder.id)
        state.editing = true
        state.toggleSelection(refs[0].id)
        state.toggleSelection(refs[1].id)
        state.flipPage(1)
        state.toggleSelection(refs[28].id)
        state.focusIndex = 29
        let start = state.iconCenter(0, inFolder: true)
        state.dragChanged(start: start, location: CGPoint(x: start.x + 1, y: start.y + 40))
        #expect(state.folderPage == 0, "fewer pages while dragging")
        state.cancelDrag()
        #expect(state.openFolderID == folder.id)
        #expect(state.folderPage == 1, "back on the page the drag started from")
        #expect(state.focusIndex == 29, "focus is on that page")
    }

    @Test func draggingAcrossFolderPagesKeepsKeyboardFocusVisible() {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])]))
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        state.drag.folderGridFrame = CGRect(x: 0, y: 0, width: 700, height: 400)
        state.drag.folderPanelFrame = CGRect(x: 0, y: 0, width: 700, height: 440)
        state.openFolder(folder.id)
        state.focusIndex = 1
        let start = state.iconCenter(0, inFolder: true)
        let edge = CGPoint(x: 695, y: start.y)
        state.dragChanged(start: start, location: edge)
        state.drag.edgeSince = .distantPast
        state.drag.timer?.fire()

        #expect(state.folderPage == 1)
        #expect(state.focusIndex == 29, "Return must act on the folder page now shown")
        state.dragEnded(start: start, location: edge, predicted: edge)
        #expect(state.folderPage == 1)
        // Dropping App1 after App30 shifts App30 back a slot; focus stays on App30.
        #expect(state.focusIndex == 28)
        #expect(state.openFolder?.apps[safe: state.focusIndex ?? -1]?.id == refs[29].id)
    }

    @Test(arguments: [false, true])
    func releasingOverAnAppMergesOnlyAfterDwelling(dwelled: Bool) {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        let release = state.iconCenter(1, inFolder: false)
        let target = state.grid.pages[0].items[1].id
        state.dragChanged(start: start, location: release)
        #expect(state.drag.candidate == target)
        if dwelled { state.drag.mergeTarget = target }

        state.dragEnded(start: start, location: release, predicted: release)
        let folders = state.grid.pages[0].items.compactMap(\.folder)
        #expect(folders.count == (dwelled ? 1 : 0))
        #expect(Set(state.grid.allApps.map(\.name)) == ["A", "B", "C"])
    }

    @Test(arguments: [false, true])
    func anActionDroppedOnAnAppOrActionMakesAFolder(ontoAction: Bool) throws {
        let state = makeState(["A", "B"])
        let link = Action(name: "Docs", kind: .openURL(template: "https://example.com"))
        let other = Action(name: "Other", kind: .openURL(template: "https://example.org"))
        state.apply { $0.pages[0].items.insert(.action(link), at: 0) }
        if ontoAction { state.apply { $0.pages[0].items.insert(.action(other), at: 1) } }
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        let release = state.iconCenter(1, inFolder: false)
        let target = state.grid.pages[0].items[1].id
        state.dragChanged(start: start, location: release)
        #expect(state.drag.candidate == target, "an action can merge, and be merged onto")
        state.drag.mergeTarget = target
        let before = state.grid
        state.dragEnded(start: start, location: release, predicted: release)
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        #expect(folder.items.map(\.title) == (ontoAction ? ["Docs", "Other"] : ["Docs", "A"]), "in the order they were on the page")
        #expect(folder.name == "New Folder")
        state.undo()
        #expect(state.grid == before)
    }

    @Test func anActionDroppedOnAFolderJoinsItAndDragsBackOut() throws {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { _ = $0.group([apps[0].id, apps[1].id], name: "Work") }
        let link = Action(name: "Docs", kind: .openURL(template: "https://example.com"))
        state.apply { $0.pages[0].items.append(.action(link)) }
        #expect(state.grid.pages[0].items.map(\.title) == ["Work", "C", "Docs"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(2, inFolder: false)
        let release = state.iconCenter(0, inFolder: false)
        let folderID = state.grid.pages[0].items[0].id
        state.dragChanged(start: start, location: release)
        #expect(state.drag.candidate == folderID)
        state.drag.mergeTarget = folderID
        state.dragEnded(start: start, location: release, predicted: release)
        #expect(state.toast == "Added to Work")
        #expect(state.grid.folder(folderID)?.items.map(\.title) == ["A", "B", "Docs"])

        // Out again: from the open folder onto the page.
        state.openFolder(folderID)
        state.drag.folderGridFrame = CGRect(x: 100, y: 100, width: 500, height: 200)
        state.drag.folderPanelFrame = CGRect(x: 80, y: 80, width: 540, height: 240)
        let center = state.iconCenter(2, inFolder: true)
        let inner = CGPoint(x: 100 + center.x, y: 100 + center.y)
        let outside = CGPoint(x: 650, y: 450)
        state.dragChanged(start: inner, location: outside)
        #expect(state.drag.ids == [link.id])
        #expect(state.openFolderID == nil, "dragging it out closes the folder")
        state.dragEnded(start: inner, location: outside, predicted: outside)
        #expect(state.grid.locate(link.id)?.folderIndex == nil)
        #expect(state.grid.folder(folderID)?.items.map(\.title) == ["A", "B"])
        state.undo()
        #expect(state.grid.folder(folderID)?.items.map(\.title) == ["A", "B", "Docs"])
    }

    @Test func aDropUsesTheReleasePosition() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        state.dragChanged(start: start, location: start)
        #expect(state.drag.active)

        // The release can arrive beyond the last movement event, in the gap after C.
        let release = CGPoint(x: 320, y: start.y)
        state.dragEnded(start: start, location: release, predicted: release)
        #expect(state.grid.allApps.map(\.name) == ["B", "C", "A"])
    }

    /// Released on an icon's centre before the merge arms, the item takes that icon's slot, as a
    /// release just beside it does, rather than going back where it started.
    @Test(arguments: [(1, ["B", "A", "C"]), (2, ["B", "C", "A"])])
    func aQuickDropOnAnIconTakesItsSlot(target: Int, expected: [String]) {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        let center = state.iconCenter(target, inFolder: false)
        state.dragChanged(start: start, location: center)
        #expect(state.drag.candidate != nil)
        #expect(state.drag.mergeTarget == nil)
        state.dragEnded(start: start, location: center, predicted: center)
        #expect(state.grid.pages[0].items.compactMap(\.folder).isEmpty)
        #expect(state.grid.allApps.map(\.name) == expected)
    }

    @Test func releasingAwayFromAMergeTargetDoesNotMakeAFolder() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500)
        let start = state.iconCenter(0, inFolder: false)
        let target = state.grid.pages[0].items[1].id
        state.dragChanged(start: start, location: state.iconCenter(1, inFolder: false))
        // The dwell timer has armed the merge before the final motion/release.
        state.drag.mergeTarget = target
        let release = CGPoint(x: 320, y: start.y)
        state.dragEnded(start: start, location: release, predicted: release)
        #expect(state.grid.pages[0].items.compactMap(\.folder).isEmpty)
        #expect(state.grid.allApps.map(\.name) == ["B", "C", "A"])
    }

    @Test func escapeEndsTheDragForTheRestOfTheGesture() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500) // 100 × 100 cells
        let start = CGPoint(x: 50, y: 50)
        state.dragChanged(start: start, location: CGPoint(x: 120, y: 60))
        #expect(state.drag.active)

        state.drag.cancel() // Esc
        state.dragChanged(start: start, location: CGPoint(x: 160, y: 60))
        #expect(!state.drag.active, "the same gesture must not pick the item up again")
        state.dragEnded(start: start, location: CGPoint(x: 260, y: 60), predicted: CGPoint(x: 260, y: 60))
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"])

        // The next gesture works normally.
        state.dragChanged(start: start, location: CGPoint(x: 120, y: 60))
        #expect(state.drag.active)
        state.drag.reset()
    }
}
