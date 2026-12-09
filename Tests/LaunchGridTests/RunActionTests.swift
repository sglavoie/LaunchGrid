import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct RevealTests {
    @Test func aSearchResultInEditModeIsShownWhereItIs() throws {
        let state = makeState((1...40).map { "App\($0)" })
        state.apply { $0.normalize() } // 35 on the first page, 5 on the next
        let ids = state.grid.pages[0].items.map(\.id)
        state.apply { _ = $0.group([ids[3], ids[4]], name: "F") }
        state.editing = true

        state.query = "App38"
        state.activateResult(try #require(state.searchResults.first))
        #expect(state.query.isEmpty && state.editing)
        #expect(state.currentPage == 1 && state.openFolderID == nil)
        #expect(state.currentItems[state.focusIndex ?? -1].title == "App38")

        state.query = "App5"
        state.activateResult(try #require(state.searchResults.first { $0.title == "App5" }))
        let folder = try #require(state.openFolder)
        #expect(state.currentPage == 0 && folder.name == "F")
        #expect(folder.apps[state.focusIndex ?? -1].title == "App5")
    }
}

@MainActor @Suite(.tempDir) struct PageShownTests {
    /// One page per app.
    func onePagePerApp(_ names: [String]) -> AppState {
        let state = makeState(names)
        state.apply { g in g.pages = g.allApps.map { Page(items: [.app($0)]) } }
        return state
    }

    @Test func thePageShownStaysWhenAnEarlierOneGoes() {
        let state = onePagePerApp(["X", "F", "Y"])
        state.goToPage(1)
        state.apply { $0.pages.remove(at: 0) } // as a rescan can
        #expect(state.currentItems.map(\.title) == ["F"])
    }

    @Test func endingASearchReopensTheFolderOnItsPage() throws {
        let state = onePagePerApp(["X", "A", "B", "Y"])
        state.apply { g in
            g.pages[1].items += g.pages[2].items
            g.pages.remove(at: 2)
            _ = g.group(g.pages[1].items.map(\.id), name: "F")
        }
        let folder = try #require(state.grid.pages[1].items.first?.folder)
        state.goToPage(1)
        state.openFolder(folder.id)
        state.folderBeforeSearch = (folder.id, 0) // as typing does
        state.openFolderID = nil
        state.query = "y"
        state.apply { $0.pages.remove(at: 0) }
        state.currentPage = 1 // wherever the view was left
        state.endSearch()
        #expect(state.openFolderID == folder.id)
        #expect(state.currentItems.first?.id == folder.id, "over its own page")
    }

    @Test func undoingAPageDeletionShowsThePage() {
        let state = onePagePerApp(["A", "B", "C"])
        state.goToPage(1)
        state.deleteCurrentPage()
        #expect(state.currentPage == 0)
        state.undo()
        #expect(state.currentItems.map(\.title) == ["B"])
        state.redo()
        #expect(state.grid.pages.count == 2)
    }

    @Test func undoingAMoveThatEmptiedAPageShowsThatPage() throws {
        let state = onePagePerApp(["A", "B", "C"])
        let c = try #require(state.grid.pages[2].items.first?.id)
        state.moveToPage([c], page: 0)
        #expect(state.grid.pages.count == 2)
        state.undo()
        #expect(state.currentItems.map(\.title) == ["C"])
    }

    @Test func undoingAChangeOnThePageShownStaysThere() throws {
        let state = onePagePerApp(["A", "B", "C"])
        state.goToPage(2)
        let c = try #require(state.currentItems.first?.id)
        state.apply { $0.rename(c, to: "Renamed") }
        state.undo()
        #expect(state.currentPage == 2)
    }

    @Test func movingNothingLeftToANewPageAddsNoPage() {
        let state = makeState(["A"])
        let undoable = state.canUndo
        state.moveToPage([UUID()], pageID: nil)
        #expect(state.grid.pages.count == 1)
        #expect(state.canUndo == undoable)
    }
}

@MainActor @Suite(.serialized) struct SearchInputTests {
    @Test(arguments: ["👩‍💻", "क्‍ष", "می\u{200C}نویسم"])
    func committedTextKeepsUnicodeJoiners(text: String) {
        let input = SearchInputView()
        var inserted = ""
        input.onInsert = { inserted += $0 }
        input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(inserted == text)
    }

    @Test(arguments: ["\n", "\t", "\u{7}", "\u{F700}"])
    func controlAndFunctionKeysDoNotBecomeSearchText(text: String) {
        let input = SearchInputView()
        var inserted = ""
        input.onInsert = { inserted += $0 }
        input.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(inserted.isEmpty)
    }
}

@MainActor @Suite struct WindowFrameTests {
    @Test func aSavedFrameFollowsItsDisplayWhenTheDisplaysAreRearranged() {
        let right = NSRect(x: 1512, y: 0, width: 2560, height: 1440)
        let saved = OverlayController.savedFrame(NSRect(x: 1612, y: 100, width: 1000, height: 700), on: right)
        // Now to the left of the main display.
        let left = NSRect(x: -2560, y: 0, width: 2560, height: 1440)
        #expect(OverlayController.frame(saved: saved, on: left) == NSRect(x: -2460, y: 100, width: 1000, height: 700))
    }

    @Test func aFrameSavedInGlobalCoordinatesStillLoads() {
        let display = NSRect(x: 1512, y: 0, width: 2560, height: 1440)
        #expect(OverlayController.frame(saved: "{{1612, 100}, {1000, 700}}", on: display) == NSRect(x: 1612, y: 100, width: 1000, height: 700))
    }
}

@MainActor @Suite(.tempDir) struct ActionSearchTests {
    let github = Action(name: "Search GitHub", keywords: ["gh"], kind: .openURL(template: "https://github.com/search?q={query}"),
                        showsOnGrid: false)

    @Test func searchOnlyActionsAreAmongTheResultsWithTheirArgument() throws {
        let state = makeState(["GHex", "Notes"])
        state.apply { $0.hiddenActions = [github] }
        state.query = "gh launchgrid"
        let first = try #require(state.searchResults.first)
        #expect(first.id == github.id && first.argument == "launchgrid")
        state.query = "gh"
        #expect(state.allSearchResults.map(\.title) == ["Search GitHub", "GHex"])
    }

    @Test func revealingASearchOnlyActionInEditModeDoesNothing() throws {
        let state = makeState(["GHex", "Notes"])
        state.apply { $0.hiddenActions = [github] }
        state.editing = true
        state.query = "gh"
        state.activateResult(try #require(state.searchResults.first))
        #expect(state.query == "gh" && state.editing && state.toast == nil)
    }

    @Test func revealingAnActionOnAPageInEditModeShowsIt() throws {
        let state = makeState((1...40).map { "App\($0)" })
        state.apply { $0.normalize() } // 35 on the first page, 5 on the next
        var shown = github
        shown.showsOnGrid = true
        state.apply { $0.pages[1].items.append(.action(shown)) }
        state.editing = true
        state.query = "gh"
        state.activateResult(try #require(state.searchResults.first))
        #expect(state.query.isEmpty && state.currentPage == 1)
        #expect(state.currentItems[state.focusIndex ?? -1].id == github.id)
    }

    @Test func returnOnAnActionResultRunsItWithTheArgument() async throws {
        let state = makeState(["Notes"])
        let opener = FakeOpener()
        opener.install(on: state)
        state.apply { $0.hiddenActions = [github] }
        state.query = "gh launch grid"
        state.activateResult(try #require(state.searchResults.first))
        try await opener.waitForOpens(1)
        #expect(opener.opened == [URL(string: "https://github.com/search?q=launch%20grid")!])
    }

    @Test func focusOnAnActionResultSurvivesAGridChange() throws {
        let state = makeState(["GHex", "Notes", "Ghost"])
        state.apply { $0.hiddenActions = [github] }
        state.query = "gh"
        state.focusIndex = 0
        let focused = try #require(state.searchResults.first)
        state.apply { g in g.pages[0].items.insert(.app(AppRef(bundleID: "com.test.gh", path: "/Applications/gh.app", name: "gh")), at: 0) }
        #expect(state.searchResults[try #require(state.focusIndex)].id == focused.id)
    }
}

/// Records what actions open, in place of the system.
@MainActor final class FakeOpener {
    private(set) var opened: [URL] = []
    private(set) var openedWith: [(file: URL, app: URL)] = []
    private(set) var activates: [Bool] = []
    var failure: Error?

    var lacksAccess: Set<String> = []

    func system(existing: Set<String>? = nil) -> ActionRunner.System {
        ActionRunner.System(
            open: { [self] url, config in
                activates.append(config.activates)
                if let failure { throw failure }
                opened.append(url)
                return nil
            },
            openWith: { [self] url, app, config in
                activates.append(config.activates)
                if let failure { throw failure }
                openedWith.append((url, app))
                return nil
            },
            access: { URL(fileURLWithPath: $0) },
            lacksAccess: { [self] in lacksAccess.contains($0) },
            exists: { existing?.contains($0) ?? true }
        )
    }

    func install(on state: AppState, existing: Set<String>? = nil) {
        state.actionRunner = ActionRunner(system: system(existing: existing))
    }

    func waitForOpens(_ count: Int) async throws {
        for _ in 0..<200 where opened.count + openedWith.count < count { try await Task.sleep(for: .milliseconds(5)) }
        #expect(opened.count + openedWith.count == count)
    }
}

@MainActor @Suite struct ActionPlanTests {
    func url(_ kind: ActionKind, _ argument: String? = nil) throws -> String {
        guard case .open(let url) = try ActionRunner.plan(kind, argument: argument) else { return "" }
        return url.absoluteString
    }

    @Test func theArgumentGoesIntoTheLinkEncodedAsAQueryValue() throws {
        let kind = ActionKind.openURL(template: "https://example.com/s?q={query}&lang=en")
        #expect(try url(kind, "swift & c++ #1/2") == "https://example.com/s?q=swift%20%26%20c%2B%2B%20%231%2F2&lang=en")
        #expect(try url(kind, "café") == "https://example.com/s?q=caf%C3%A9&lang=en")
        #expect(try url(kind) == "https://example.com/s?q=&lang=en", "no argument leaves it empty")
        #expect(try url(.openURL(template: "obsidian://open?vault={query}"), "Notes") == "obsidian://open?vault=Notes")
    }

    @Test func aTemplateThatIsNotALinkFails() {
        for template in ["not a link", "example.com", "", "https://exa mple.com", "{query}"] {
            #expect(throws: ActionRunner.Failure.invalidLink, "\(template)") {
                try ActionRunner.plan(.openURL(template: template), argument: nil)
            }
        }
        #expect(ActionRunner.Failure.invalidLink.localizedDescription == "Not a valid link")
    }

    @Test func aShortcutRunsByNameWithItsInputOrTheArgument() throws {
        #expect(try url(.shortcut(name: "Make GIF", input: nil)) == "shortcuts://run-shortcut?name=Make%20GIF")
        #expect(try url(.shortcut(name: "Log", input: nil), "a&b") == "shortcuts://run-shortcut?name=Log&input=text&text=a%26b")
        #expect(try url(.shortcut(name: "Log", input: "note: {query}"), "hi") == "shortcuts://run-shortcut?name=Log&input=text&text=note%3A%20hi")
        #expect(try url(.shortcut(name: "Log", input: "fixed"), nil) == "shortcuts://run-shortcut?name=Log&input=text&text=fixed")
        #expect(try url(.shortcut(name: "Log", input: "{query}"), nil) == "shortcuts://run-shortcut?name=Log", "an empty input is none")
        #expect(throws: ActionRunner.Failure.noShortcut) { try ActionRunner.plan(.shortcut(name: " ", input: nil), argument: nil) }
    }

    @Test func aFileOpensWithItsApp() throws {
        #expect(try ActionRunner.plan(.openFile(path: "/Users/x/a.txt", appPath: "/Applications/TextEdit.app"), argument: "ignored")
                == .openFile(path: "/Users/x/a.txt", appPath: "/Applications/TextEdit.app"))
        #expect(try ActionRunner.plan(.openFile(path: "/Users/x/a.txt", appPath: ""), argument: nil) == .openFile(path: "/Users/x/a.txt", appPath: nil))
        #expect(throws: ActionRunner.Failure.noFile) { try ActionRunner.plan(.openFile(path: "", appPath: nil), argument: nil) }
    }

    @Test func aMissingFileOrAppIsSaidByName() async throws {
        let opener = FakeOpener()
        let runner = ActionRunner(system: opener.system(existing: ["/Users/x/a.txt"]))
        await #expect(throws: ActionRunner.Failure.fileNotFound("/Users/x/gone.txt")) {
            try await runner.perform(.openFile(path: "/Users/x/gone.txt", appPath: nil))
        }
        await #expect(throws: ActionRunner.Failure.appNotFound("/Applications/Gone.app")) {
            try await runner.perform(.openFile(path: "/Users/x/a.txt", appPath: "/Applications/Gone.app"))
        }
        #expect(ActionRunner.Failure.fileNotFound("/Users/x/gone.txt").localizedDescription == "“gone.txt” could not be found.")

        // Seen but not ours to hand on, in the sandbox: the system's vague failure becomes this.
        opener.failure = CocoaError(.fileReadNoPermission)
        opener.lacksAccess = ["/Users/x/a.txt"]
        await #expect(throws: ActionRunner.Failure.noAccess("/Users/x/a.txt")) {
            try await runner.perform(.openFile(path: "/Users/x/a.txt", appPath: nil))
        }
        opener.lacksAccess = []
        await #expect(throws: CocoaError.self) { try await runner.perform(.openFile(path: "/Users/x/a.txt", appPath: nil)) }
        #expect(opener.opened.isEmpty && opener.openedWith.isEmpty)
    }
}

@MainActor @Suite(.tempDir) struct RunActionTests {
    let link = Action(name: "Docs", kind: .openURL(template: "https://example.com/docs"))
    let broken = Action(name: "Broken", kind: .openURL(template: "not a link"))
    let file = Action(name: "Notes", kind: .openFile(path: "/Users/x/notes.txt", appPath: "/Applications/TextEdit.app"))

    func state(with actions: [Action], opener: FakeOpener) -> AppState {
        let state = makeState(["A"])
        opener.install(on: state)
        state.apply { $0.pages[0].items += actions.map(GridItem.action) }
        state.isShown = true
        return state
    }

    @Test func runningHidesTheGridFirstAndOpensInFront() async throws {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        var hid = 0
        state.onHideForLaunch = { hid += 1 }
        await state.run(link, argument: nil)?.value
        #expect(hid == 1 && opener.opened == [URL(string: "https://example.com/docs")!] && opener.activates == [true])
        #expect(state.toast == nil)
    }

    @Test func withTheGridStayingUpItOpensBehind() async throws {
        let opener = FakeOpener()
        let state = state(with: [file], opener: opener)
        state.prefs.hideAfterLaunch = false
        var hid = 0
        state.onHideForLaunch = { hid += 1 }
        await state.run(file, argument: nil)?.value
        #expect(hid == 0 && opener.activates == [false])
        #expect(opener.openedWith.map(\.file.path) == ["/Users/x/notes.txt"])
        #expect(opener.openedWith.map(\.app.path) == ["/Applications/TextEdit.app"])
    }

    @Test func aLinkThatIsNotOneFailsInAToastBeforeHiding() async throws {
        let opener = FakeOpener()
        let state = state(with: [broken], opener: opener)
        var hid = 0
        state.onHideForLaunch = { hid += 1 }
        #expect(state.run(broken, argument: nil) == nil)
        #expect(hid == 0 && opener.activates.isEmpty)
        #expect(state.toast == "Could not run Broken: Not a valid link")
    }

    @Test func aFailureOnceHiddenIsAnAlertAndWhileShownAToast() async throws {
        let opener = FakeOpener()
        opener.failure = ActionRunner.Failure(message: "No app can open it")
        let state = state(with: [link], opener: opener)
        var errors: [String] = []
        state.onError = { title, detail in errors.append("\(title) | \(detail)") }
        state.onHideForLaunch = { state.isShown = false }
        await state.run(link, argument: nil)?.value
        #expect(errors == ["Could not run Docs | No app can open it"] && state.toast == nil)

        state.isShown = true
        state.prefs.hideAfterLaunch = false
        await state.run(link, argument: nil)?.value
        #expect(state.toast == "Could not run Docs: No app can open it" && errors.count == 1)
    }

    @Test func anActionChangedSinceTheTileWasDrawnRunsAsItIsNow() async throws {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        var edited = link
        edited.kind = .openURL(template: "https://example.com/new")
        state.apply { $0.updateAction(edited) }
        await state.run(link, argument: nil)?.value
        #expect(opener.opened == [URL(string: "https://example.com/new")!])

        state.apply { $0.remove([link.id], installed: []) }
        #expect(state.run(link, argument: nil) == nil, "a removed action doesn't run")
    }

    @Test func clickingAnActionTileAndItsMenusOpenRunIt() async throws {
        let opener = FakeOpener()
        let state = state(with: [link, file], opener: opener)
        state.activate(.action(link))
        try await opener.waitForOpens(1)
        let menu = MenuEntry.item(.action(link), state: state)
        guard case .action(let open) = menu.first(where: { $0.title == "Open" })?.kind else {
            Issue.record("expected Open")
            return
        }
        open()
        try await opener.waitForOpens(2)
    }

    @Test func anActionsMenuOffersWhatSuitsIt() throws {
        let opener = FakeOpener()
        let state = state(with: [link, file], opener: opener)
        let titles = { (item: GridItem) in MenuEntry.item(item, state: state).map(\.title).filter { !$0.isEmpty } }
        #expect(titles(.action(link)) == ["Open", "Edit Action…", "Rename…", "Move to Page", "Select", "Remove from Grid"])
        #expect(titles(.action(file)) == ["Open", "Show in Finder", "Quick Look", "Edit Action…", "Rename…", "Move to Page", "Select", "Remove from Grid"])

        // With an app selected too, grouping as well.
        state.selection = [link.id, state.grid.allApps[0].id]
        #expect(titles(.action(link)).contains("Group 2 Items"))
        #expect(titles(.action(link)).contains("Move 2 Items to Page"))

        // A search-only action is on no page: nothing to move.
        state.selection = []
        state.setShowsOnGrid(link.id, false)
        let hidden = try #require(state.grid.item(link.id))
        #expect(state.grid.locate(link.id) == nil)
        #expect(!titles(hidden).contains("Move to Page"))
    }

    @Test func aSelectionWithAnActionGroupsIntoAFolderAndUndoes() throws {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        state.apply { $0.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: "/Applications/B.app", name: "B"))) }
        state.selection = Set(state.currentItems.map(\.id))
        #expect(state.canGroup(state.orderedSelection))
        let before = state.grid
        state.groupSelection()
        let folder = try #require(state.openFolder)
        #expect(folder.items.map(\.title) == ["A", "Docs", "B"])
        #expect(state.grid.pages[0].items.count == 1)
        state.undo()
        #expect(state.grid == before)
        state.redo()
        #expect(state.grid.folder(folder.id)?.items.map(\.title) == ["A", "Docs", "B"])

        // A search-only action has no slot to group.
        let hidden = Action(name: "Hidden", kind: .openURL(template: "https://example.com"), showsOnGrid: false)
        state.apply { $0.addAction(hidden) }
        #expect(!state.canGroup([hidden.id, folder.id]))
    }

    @Test func anActionInAFolderRunsFromItAndIsFoundBySearch() async throws {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        let a = state.grid.allApps[0]
        state.apply { _ = $0.group([a.id, link.id], name: "Dev") }
        let folder = try #require(state.grid.pages[0].items.first?.folder)
        #expect(folder.items.map(\.id) == [a.id, link.id])
        state.openFolder(folder.id)

        // Clicked (or Return) inside the open folder: it runs, as on a page.
        state.activate(folder.items[1].gridItem)
        try await opener.waitForOpens(1)
        #expect(opener.opened == [URL(string: "https://example.com/docs")!])

        // Search finds it inside the folder; revealing it opens the folder with focus on it.
        state.closeFolder()
        state.isShown = true
        state.query = "docs"
        #expect(state.searchResults.map(\.id) == [link.id])
        state.reveal(.action(link))
        #expect(state.query.isEmpty)
        #expect(state.openFolderID == folder.id)
        #expect(state.focusIndex == 1)

        // Removing the folder says how many items went, actions included.
        state.closeFolder()
        state.remove([folder.id])
        #expect(state.toast == "Removed 2 items — ⌘Z to undo")
        #expect(state.grid.allActions.isEmpty)
        state.undo()
        #expect(state.grid.folder(folder.id)?.items.map(\.id) == [a.id, link.id])
    }

    @Test func editingAnActionInAFolderKeepsItThereAndUndoes() throws {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        let a = state.grid.allApps[0]
        state.apply { _ = $0.group([a.id, link.id], name: "Dev") }
        let folderID = try #require(state.grid.pages[0].items.first?.id)
        var edited = link
        edited.name = "Docs 2"
        state.saveAction(edited, pageID: nil)
        #expect(state.grid.folder(folderID)?.items.map(\.title) == ["A", "Docs 2"])
        state.undo()
        #expect(state.grid.folder(folderID)?.items.map(\.title) == ["A", "Docs"])
    }

    @Test func renamingAnActionSaysSoAndIsUndoable() {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        state.beginRename(link.id)
        #expect(state.textEdit?.title == "Rename Action" && state.textEdit?.text == "Docs")
        state.commitTextEdit("Manual")
        #expect(state.grid.item(link.id)?.title == "Manual")
        state.undo()
        #expect(state.grid.item(link.id)?.title == "Docs")
    }

    @Test func movingAnActionToAnotherPageAndRemovingItAreUndoable() {
        let opener = FakeOpener()
        let state = state(with: [link], opener: opener)
        state.moveToPage([link.id], pageID: nil)
        #expect(state.grid.pages.count == 2 && state.grid.pages[1].items.map(\.id) == [link.id])
        state.remove([link.id])
        #expect(state.grid.allActions.isEmpty && state.toast == "Removed Docs — ⌘Z to undo")
        state.undo()
        #expect(state.grid.allActions.map(\.id) == [link.id])
    }
}
