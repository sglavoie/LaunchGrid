import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// Spring cleaning in the app: counting what's in use, the tiles fading, and the panel putting
/// what's gone unused away in the attic.
@MainActor @Suite(.tempDir) struct SpringCleaningAppTests {
    let day: TimeInterval = 24 * 3600

    /// A state whose clock is moved on by `days` from when the grid was made.
    func aged(_ names: [String], days: Double) -> (AppState, Date) {
        let state = makeState(names)
        let start = Date()
        state.clock = { start.addingTimeInterval(days * 24 * 3600) }
        return (state, start)
    }

    func id(_ state: AppState, _ name: String) -> UUID {
        state.grid.allApps.first { $0.name == name }!.id
    }

    @Test func countingBeginsWithTheLayout() {
        let state = makeState(["A", "B"])
        #expect(state.prefs.lastUse.marks.keys.sorted() == ["app:com.test.A", "app:com.test.B"])
        #expect(state.prefs.lastUse.marks.values.allSatisfy { !$0.used })
    }

    @Test func tilesFadeAsThePeriodGoesByAndComeBackWhenUsed() {
        let (state, _) = aged(["A", "B"], days: 0)
        let a = GridItem.app(state.grid.allApps[0])
        #expect(state.cleaningFade(a) == 0)
        let start = Date()
        state.clock = { start.addingTimeInterval(91 * 24 * 3600) }
        #expect(state.cleaningFade(a) == 1)
        // Opened from here, it has its colour back at once.
        state.recordUse(a)
        #expect(state.cleaningFade(a) == 0)
        // Running, however it was opened, it doesn't fade either.
        let b = GridItem.app(state.grid.allApps[1])
        #expect(state.cleaningFade(b) == 1)
        state.runningApps = ["com.test.B"]
        #expect(state.cleaningFade(b) == 0)
        // Kept, nor does it; and with the setting off, nothing does.
        state.runningApps = []
        state.keepFromCleaning("app:com.test.B")
        #expect(state.cleaningFade(b) == 0)
        state.prefs.keptFromCleaning = []
        state.prefs.fadeUnused = false
        #expect(state.cleaningFade(b) == 0)
    }

    @Test func seenRunningCountsAsAUse() {
        let (state, _) = aged(["A", "B"], days: 100)
        state.runningApps = ["com.test.A"]
        state.noteRunningInUse()
        state.runningApps = []
        #expect(state.cleaningCandidates.map(\.item.title) == ["B"])
    }

    @Test func putsTheTickedOnesAwayInTheAtticAsOneUndoStep() {
        let (state, _) = aged(["A", "B", "C"], days: 100)
        #expect(state.cleaningCandidates.map(\.item.title) == ["A", "B", "C"])
        state.showSpringCleaning()
        state.cleaningUnticked = [id(state, "B")]
        #expect(state.cleaningTicked == [id(state, "A"), id(state, "C")])
        state.moveToAttic(state.cleaningTicked)
        #expect(!state.showingSpringCleaning)
        let attic = try! #require(state.attic)
        #expect(attic.name == "Attic")
        #expect(attic.apps.map(\.name) == ["A", "C"])
        #expect(state.grid.pages[0].items.map(\.title) == ["B", "Attic"])
        #expect(state.toast?.contains("Put 2 items away in Attic") == true)
        // What's in the attic isn't offered again.
        #expect(state.cleaningCandidates.map(\.item.title) == ["B"])
        // More go into the same attic, even renamed.
        state.apply { $0.rename(attic.id, to: "Old Things") }
        state.moveToAttic([id(state, "B")])
        #expect(state.attic?.id == attic.id)
        #expect(state.attic?.apps.map(\.name) == ["A", "C", "B"])
        state.undo()
        #expect(state.grid.pages[0].items.map(\.title) == ["B", "Old Things"])
        state.undo()
        state.undo()
        #expect(state.grid.pages[0].items.map(\.title) == ["A", "B", "C"])
        // Undone, the clock carries on rather than starting again.
        #expect(state.cleaningCandidates.count == 3)
    }

    @Test func loadingSavedLayoutRestoresItsAttic() throws {
        let (state, _) = aged(["Calculator", "Notes"], days: 100)
        let calculator = id(state, "Calculator"), notes = id(state, "Notes")
        state.moveToAttic([calculator])
        let attic = try #require(state.attic)
        let saved = try GridStore.encode(state.grid)
        state.undo()

        state.replaceGrid(try GridStore.decode(saved))

        #expect(state.attic?.id == attic.id)
        #expect(state.cleaningTicked == [notes])
        state.moveToAttic([notes])
        #expect(state.grid.folder(attic.id)?.itemIDs == [calculator, notes])
    }

    @Test func upgradesTheMatchingAtticFromOlderLayouts() throws {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        let store = GridStore(url: TempDir.url.appendingPathComponent("grid.json"))
        let app = AppRef(bundleID: "com.test.Notes", path: "/Applications/Notes.app", name: "Notes")
        let folder = Folder(name: "Storage", apps: [app])
        let legacy = Grid(pages: [Page(items: [.folder(folder)])])
        defaults.set(folder.id.uuidString, forKey: "atticFolderID")
        try store.save(legacy)

        let state = AppState(prefs: Preferences(defaults: defaults), store: store)
        #expect(state.attic?.id == folder.id)
        #expect(state.saveNow())
        #expect(try store.load().atticFolderID == folder.id)

        state.replaceGrid(Grid(pages: [Page(items: [.folder(Folder(name: "Storage", apps: [app]))])]))
        #expect(state.grid.atticFolderID == nil)
        state.replaceGrid(legacy)
        #expect(state.attic?.id == folder.id)
    }

    @Test func undoAndRedoRestoreTheCorrespondingAttic() throws {
        let (state, _) = aged(["Calculator"], days: 100)
        state.moveToAttic(state.cleaningTicked)
        let original = try #require(state.attic)
        state.apply { $0.ungroup(original.id) }
        state.moveToAttic(state.cleaningTicked)
        let replacement = try #require(state.attic)
        #expect(original.id != replacement.id)

        state.undo()
        state.undo()
        #expect(state.attic?.id == original.id)
        #expect(state.cleaningCandidates.isEmpty)

        state.redo()
        #expect(state.cleaningTicked == original.itemIDs)
        state.redo()
        #expect(state.attic?.id == replacement.id)
        #expect(state.cleaningCandidates.isEmpty)
    }

    private func key(_ code: Int, _ text: String, modifiers: NSEvent.ModifierFlags = [], isARepeat: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                     timestamp: 0, windowNumber: 0, context: nil, characters: text,
                                     charactersIgnoringModifiers: text, isARepeat: isARepeat, keyCode: UInt16(code)))
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter])
    func puttingItemsAwayRequiresAFreshReturn(_ code: Int) throws {
        let (state, _) = aged(["A", "B"], days: 100)
        let overlay = OverlayController(state: state)
        let original = state.grid
        state.perform(.springCleaning)

        #expect(overlay.handleSpringCleaningKey(try key(code, "\r", isARepeat: true)) == nil)
        #expect(state.showingSpringCleaning)
        #expect(state.grid == original)

        #expect(overlay.handleSpringCleaningKey(try key(code, "\r")) == nil)
        #expect(!state.showingSpringCleaning)
        #expect(state.attic?.apps.map(\.name) == ["A", "B"])
    }

    @Test(arguments: [kVK_Return, kVK_ANSI_KeypadEnter])
    func holdingReturnAfterDismissalLeavesTheSearchResultAlone(_ code: Int) throws {
        let state = makeState()
        let overlay = OverlayController(state: state)
        let panel = NSPanel()
        state.query = "Keyboard Shortcuts"
        state.showSpringCleaning()

        _ = overlay.handleOverlayKey(try key(code, "\r"), in: panel)
        #expect(!state.showingSpringCleaning)
        _ = overlay.handleOverlayKey(try key(code, "\r", isARepeat: true), in: panel)
        try #require(!state.showingShortcuts)

        _ = overlay.handleOverlayKey(try key(code, "\r"), in: panel)
        #expect(state.showingShortcuts)
    }

    @Test func springCleaningForwardsControlKeysWithoutTypingIntoSearch() throws {
        let state = makeState(["A"])
        let overlay = OverlayController(state: state)
        state.showSpringCleaning()
        for event in [try key(kVK_Tab, "\t"), try key(kVK_Tab, "\t", modifiers: .shift), try key(kVK_Space, " ")] {
            #expect(overlay.handleSpringCleaningKey(event) === event)
        }
        #expect(overlay.handleSpringCleaningKey(try key(kVK_ANSI_A, "a")) == nil)
        #expect(state.query.isEmpty)
        #expect(state.showingSpringCleaning)
    }

    @Test func redoShortcutInSpringCleaningRestoresTheUndonePage() {
        let state = makeState(["A"])
        state.newPage()
        state.newPage()
        let pages = state.grid.pages
        state.undo()
        state.showSpringCleaning()

        state.handleUndoShortcut([.command, .shift])

        #expect(!state.showingSpringCleaning)
        #expect(state.grid.pages == pages)
    }

    @Test func removingFromThePanelRemovesAsDeleteDoes() {
        let (state, _) = aged(["A", "B"], days: 100)
        state.showSpringCleaning()
        state.removeUnused([id(state, "A")])
        #expect(!state.showingSpringCleaning)
        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.grid.removedBundleIDs.contains("com.test.A"))
    }

    @Test func searchFindsThePanel() {
        let state = makeState(["A"])
        #expect(AppCommand.matches("tidy") == [.springCleaning])
        #expect(AppCommand.matches("attic") == [.springCleaning])
        #expect(AppCommand.matches("spring") == [.springCleaning])
        state.perform(.springCleaning)
        #expect(state.showingSpringCleaning)
        state.didHide()
        #expect(!state.showingSpringCleaning)
    }
}
