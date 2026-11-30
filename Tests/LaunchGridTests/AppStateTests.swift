import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// A fresh temporary folder and settings domain for each test, removed when the test ends.
/// Suites using `makeState`, `testPreferences` or `TempDir.current` carry the `.tempDir` trait.
struct TempDir: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal static var current: URL?

    var isRecursive: Bool { true }

    func scopeProvider(for test: Test, testCase: Test.Case?) -> TempDir? {
        testCase == nil ? nil : self
    }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            UserDefaults().removePersistentDomain(forName: TempDir.suiteName(for: dir))
        }
        try await TempDir.$current.withValue(dir) { try await function() }
    }

    /// The current test's folder; a test without the trait would leave its folder behind.
    static var url: URL {
        guard let current else { preconditionFailure("add the .tempDir trait to this suite") }
        return current
    }

    static func suiteName(for dir: URL) -> String {
        "com.sglavoie.launchgrid.tests.\(dir.lastPathComponent)"
    }
}

extension Trait where Self == TempDir {
    static var tempDir: TempDir { TempDir() }
}

/// Settings in the current test's own domain, never the app's.
@MainActor
func testPreferences() -> Preferences {
    Preferences(defaults: UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!)
}

@MainActor
func makeState(_ names: [String] = []) -> AppState {
    let dir = TempDir.url
    let state = AppState(prefs: testPreferences(), store: GridStore(url: dir.appendingPathComponent("grid.json")))
    let apps = names.map { GridItem.app(AppRef(bundleID: "com.test.\($0)", path: "/Applications/\($0).app", name: $0)) }
    state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: apps)]))
    return state
}

func installed(_ name: String) -> InstalledApp {
    InstalledApp(bundleID: "com.test.\(name)", path: "/Applications/\(name).app", name: name)
}

@MainActor @Suite(.tempDir) struct PreferencesTests {
    @Test func aPatternColourLeavesTheSolidColourAsItWas() {
        let prefs = testPreferences()
        prefs.solidColor = NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
        let image = NSImage(size: NSSize(width: 2, height: 2))
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        image.addRepresentation(rep)
        prefs.solidColor = NSColor(patternImage: image)
        #expect(prefs.solidColorHex == "#FF0000")
    }

    @Test(arguments: [-1, 65_536, Int(UInt32.max), Int.max])
    func outOfRangeShortcutKeyCodesFallBackToSpace(code: Int) {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        defaults.set(code, forKey: "hotkeyKeyCode")

        #expect(Preferences(defaults: defaults).hotkeyKeyCode == UInt32(kVK_Space))
    }

    @Test(arguments: [-1, 65_536, Int(UInt32.max), Int.max])
    func outOfRangeShortcutKeyCodesHaveNoTranslatedCharacter(code: Int) {
        #expect(KeyCombo.characterName(code) == nil)
        #expect(KeyCombo.keyName(code) == String(localized: "Key \(code)"))
    }

    @Test(arguments: [kVK_ANSI_A, kVK_Space, kVK_F20, kVK_ANSI_KeypadEnter])
    func validShortcutKeyCodesAreKept(code: Int) {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        defaults.set(code, forKey: "hotkeyKeyCode")

        #expect(Preferences(defaults: defaults).hotkeyKeyCode == UInt32(code))
    }

    @Test func invalidAppearanceDefaultsAreSafeToDisplay() {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        defaults.set(Double.nan, forKey: "blurRadius")
        defaults.set(Double.infinity, forKey: "backgroundOpacity")
        defaults.set(-5.0, forKey: "iconScale")

        let prefs = Preferences(defaults: defaults)
        #expect(prefs.blurRadius == 30)
        #expect(prefs.backgroundOpacity == 0.25)
        #expect(prefs.iconScale == 0.6)
        #expect(Int(prefs.blurRadius) == 30)
    }

    @Test func outOfRangeAppearanceDefaultsAreClamped() {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        defaults.set(100.0, forKey: "blurRadius")
        defaults.set(-1.0, forKey: "backgroundOpacity")
        defaults.set(2.0, forKey: "iconScale")

        let prefs = Preferences(defaults: defaults)
        #expect(prefs.blurRadius == 60)
        #expect(prefs.backgroundOpacity == 0)
        #expect(prefs.iconScale == 1.4)
    }
}

@MainActor @Suite(.tempDir) struct UndoTests {
    @Test(arguments: [false, true])
    func historyDropsSelectionsMovedIntoAClosedFolder(redo: Bool) {
        let state = makeState(["A", "B", "C"])
        let apps = state.grid.allApps
        state.apply { _ = $0.group([apps[0].id, apps[1].id], name: "Work") }
        if redo {
            state.undo()
        } else {
            let folder = state.grid.pages[0].items[0].id
            state.apply { $0.ungroup(folder) }
        }
        state.selection = [apps[0].id, apps[2].id]

        if redo { state.redo() } else { state.undo() }

        #expect(state.openFolderID == nil)
        #expect(state.selection == [apps[2].id])
        state.remove(state.orderedSelection)
        #expect(state.grid.item(apps[0].id) != nil)
    }

    @Test(arguments: [false, true])
    func historyPageJumpsDropSelectionsInsideTheFolderTheyClose(redo: Bool) {
        let state = makeState()
        let app = installed("A").makeRef()
        let folder = Folder(name: "Work", apps: [app])
        let other = installed("B").makeRef()
        state.replaceGrid(Grid(pages: [Page(items: [.folder(folder)]), Page(items: [.app(other)])]))
        state.apply { $0.rename(other.id, to: "Renamed") }
        if redo { state.undo() }
        state.openFolder(folder.id)
        state.selection = [app.id, other.id]

        if redo { state.redo() } else { state.undo() }

        #expect(state.currentPage == 1)
        #expect(state.openFolderID == nil)
        #expect(state.selection == [other.id])
        state.remove(state.orderedSelection)
        #expect(state.grid.item(app.id) != nil, "Delete must not remove an app selected inside the closed folder")
    }

    @Test func undoingFolderRemovalRestoresItsTemporarilyMissingApps() {
        let state = makeState()
        state.prefs.autoAddApps = false
        let a = installed("A"), b = installed("B")
        var ref = a.makeRef()
        ref.displayName = "My App"
        let folder = Folder(name: "Work", apps: [ref, b.makeRef()])
        state.replaceGrid(Grid(pages: [Page(items: [.folder(folder)])]))
        state.catalogScanned([b])
        state.remove([folder.id])
        #expect(state.grid.isExcluded(a))
        #expect(state.grid.recentlyPruned.isEmpty)

        state.undo()
        state.catalogScanned([a, b])
        #expect(state.grid.folder(folder.id)?.apps.map(\.title) == ["My App", "B"])
        #expect(state.grid.folder(folder.id)?.apps.first?.id == ref.id)
        #expect(!state.grid.isExcluded(a))
    }

    @Test(arguments: [false, true])
    func pruneMemoryInHistoryKeepsItsBookmark(inRedo: Bool) {
        let state = makeState(["A"])
        let returning = AppRef(bundleID: "com.test.returning", path: "/Users/x/Apps/Returning.app")
        let expired = AppRef(bundleID: "com.test.expired", path: "/Users/x/Apps/Expired.app")
        var remembered = state.grid
        remembered.recentlyPruned = [
            PrunedApp(app: returning, prunedAt: Date(), pageID: remembered.pages[0].id, index: 0),
            PrunedApp(app: expired, prunedAt: Date().addingTimeInterval(-Reconciler.restoreWindow - 60),
                      pageID: remembered.pages[0].id, index: 0),
        ]
        state.replaceGrid(remembered)
        if inRedo {
            state.undo()
        } else {
            state.apply { $0.recentlyPruned = [] }
        }
        #expect(state.grid.recentlyPruned.isEmpty)
        #expect(state.appPathsInUse.contains(returning.path), "history can restore its slot and needs sandbox access")
        #expect(!state.appPathsInUse.contains(expired.path), "expired slots no longer need access")
    }

    @Test func rememberingAMovedAppIsNotAnUndoStep() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.undo()
        #expect(state.canUndo == false)
        #expect(state.canRedo)

        state.rememberPath("/Users/x/Applications/A.app", of: a.id)
        #expect(state.grid.allApps.first?.path == "/Users/x/Applications/A.app")
        #expect(state.canUndo == false)
        #expect(state.canRedo, "redo history survives")
    }

    @Test func undoDoesNotBringBackUninstalledApps() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.catalogScanned([installed("A")]) // B was uninstalled since.
        #expect(state.grid.allApps.map(\.name) == ["A"])

        state.undo()
        #expect(state.grid.allApps.map(\.title) == ["A"])
        state.redo()
        #expect(state.grid.allApps.map(\.title) == ["Renamed"])
    }

    @Test(arguments: [false, true], [false, true])
    func scansKeepRenamedAppsInTheirSlotWhenUndoingAndRedoing(autoAdd: Bool, prunedFirst: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        if prunedFirst { state.catalogScanned([installed("B")]) }
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        state.catalogScanned([renamed, installed("B")])
        // By the next scan, the new path is no longer a newly discovered copy.
        state.catalogScanned([renamed, installed("B")])

        state.undo()
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == renamed.name)
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")
    }

    /// Renamed and then renamed back (or the rename undone in Finder): the tile follows it
    /// both ways, even though a scan once listed its first path.
    @Test(arguments: [false, true])
    func anAppRenamedBackKeepsItsTile(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/Bar.app", name: "Bar")
        state.catalogScanned([renamed, installed("B")])
        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])

        state.catalogScanned([installed("A"), installed("B")])
        #expect(state.grid.allApps.map(\.path) == [installed("A").path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
    }

    /// The first scan after a launch knows the copies the last run found: Xcode deleted while
    /// LaunchGrid wasn't running doesn't make its tile Xcode-beta, there all along.
    @Test func aGoneAppDoesNotTakeOverACopyFromTheLastRun() throws {
        let dir = TempDir.url
        let prefs = testPreferences()
        prefs.autoAddApps = false
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool.app", name: "LGTest Tool")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool-beta.app", name: "LGTest Tool-beta")
        let first = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        first.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: xcode.bundleID, path: xcode.path, name: xcode.name))])]))
        first.catalogScanned([xcode, beta])
        #expect(first.grid.allApps.map(\.path) == [xcode.path])
        _ = first.saveNow()

        let next = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        next.catalogScanned([beta])
        #expect(next.grid.allApps.map(\.path) != [beta.path], "Xcode's tile isn't Xcode-beta's")

        // An app renamed while LaunchGrid wasn't running is new, so its tile still follows it.
        let renamed = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool 2.app", name: "LGTest Tool 2")
        let other = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        other.catalogScanned([beta, renamed])
        #expect(other.grid.allApps.map(\.path) == [renamed.path])
    }

    /// A folder the last scan couldn't list still had its apps: the next launch doesn't take
    /// them for new ones, so a deleted app's tile doesn't become a copy that was there all along.
    @Test func aFolderTheLastScanMissedKeepsItsAppsForTheNextLaunch() throws {
        let dir = TempDir.url
        let prefs = testPreferences()
        prefs.autoAddApps = false
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/LGTest Tool.app", name: "LGTest Tool")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Users/t/Tools/LGTest Tool-beta.app", name: "LGTest Tool-beta")
        let first = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        first.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: xcode.bundleID, path: xcode.path, name: xcode.name))])]))
        first.catalogScanned([xcode, beta], hasReadableRoot: true)
        first.catalogScanned([xcode], unlisted: ["/Users/t/Tools"], hasReadableRoot: true)
        #expect(prefs.scannedPaths.contains(beta.path))
        _ = first.saveNow()

        let next = AppState(prefs: prefs, store: GridStore(url: dir.appendingPathComponent("grid.json")))
        next.catalogScanned([beta], hasReadableRoot: true)
        #expect(next.grid.allApps.isEmpty, "Xcode's tile isn't Xcode-beta's")
    }

    @Test func pathsToRememberKeepOnlyWhatTheScanCouldNotSee() {
        let previous = ["/Applications/Gone.app", "/Users/t/Tools/Beta.app", "/Volumes/Ext/Apps/X.app"]
        let scanned = ["/Applications/New.app"]
        #expect(AppState.pathsToRemember(scanned: scanned, previous: previous, unseen: ["/Users/t/tools", "/Volumes/Ext/Apps"],
                                         hasReadableRoot: true)
            == ["/Applications/New.app", "/Users/t/Tools/Beta.app", "/Volumes/Ext/Apps/X.app"])
        #expect(AppState.pathsToRemember(scanned: scanned, previous: previous, unseen: [], hasReadableRoot: true) == scanned)
        #expect(AppState.pathsToRemember(scanned: [], previous: previous, unseen: [], hasReadableRoot: false) == previous.sorted())
        // A sibling whose name only starts the same isn't inside the folder.
        #expect(AppState.pathsToRemember(scanned: [], previous: ["/Users/t/Tools2/A.app"], unseen: ["/Users/t/Tools"],
                                         hasReadableRoot: true).isEmpty)
    }

    @Test func historyDoesNotMistakeAnExistingCopyForARename() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/Other A.app", name: "Other A")
        state.catalogScanned([installed("A"), installed("B"), copy])
        state.remove([a.id])
        let outside = AppState.OutsideRead(checked: [a.path])
        state.catalogScanned([installed("B"), copy], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.grid.recentlyPruned.first?.app.id == a.id)
        #expect(state.grid.recentlyPruned.first?.app.path == a.path)
    }

    @Test func anAppStillAtItsHistoricalPathDoesNotFollowAnotherCopy() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        state.catalogScanned([installed("A"), installed("B")])
        state.remove([a.id])
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        let outside = AppState.OutsideRead(apps: [a.path: installed("A")], checked: [a.path], existing: [a.path])
        state.catalogScanned([installed("B"), copy], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.path) == [a.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
    }

    @Test(arguments: [false, true])
    func undoingRemovalKeepsAnAppRenamedWhileItWasExcluded(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.remove([a.id])

        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")
        let outside = AppState.OutsideRead(checked: [a.path])
        state.catalogScanned([renamed, installed("B")], outside: outside)
        state.catalogScanned([renamed, installed("B")], outside: outside)
        state.undo()

        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")

        state.redo()
        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.grid.isExcluded(renamed))
        state.undo()
        #expect(state.grid.allApps.first?.path == renamed.path)
        #expect(state.grid.allApps.first?.id == a.id)
    }

    @Test func aCopyRenamedWhileRemovedKeepsItsExclusionAndUndoTile() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.apply { $0.rename(tile.id, to: "Beta") }
        state.remove([tile.id])
        let renamed = InstalledApp(bundleID: beta.bundleID, path: "/Applications/New Xcode-beta.app", name: "New Xcode-beta")
        let outside = AppState.OutsideRead(checked: [beta.path])
        state.catalogScanned([original, renamed], outside: outside)
        state.catalogScanned([original, renamed], outside: outside)

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [renamed.path])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == [original.path, renamed.path])
        #expect(state.grid.allApps.last?.id == tile.id)
        #expect(state.grid.allApps.last?.title == "Beta")
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [renamed.path])
    }

    @Test func scanDetectedMovesKeepRedoExclusionsForAppCopies() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])
        state.undo()

        let moved = InstalledApp(bundleID: beta.bundleID, path: "/Applications/Dev/Xcode-beta.app", name: beta.name)
        state.catalogScanned([original, moved])
        state.redo()

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])
    }
}

@MainActor @Suite(.tempDir) struct CatalogTests {
    @Test func launchGridLeavesItsOwnGridAndCatalog() {
        let state = makeState(["A", "LaunchGrid"])
        state.ownBundleID = "com.test.LaunchGrid"
        state.catalogScanned(["A", "B", "LaunchGrid"].map(installed))
        #expect(state.installed.map(\.name) == ["A", "B"])
        #expect(!state.grid.allApps.map(\.name).contains("LaunchGrid"))
    }

    @Test func aBuildAskedForBeforeTheFirstScanWaitsForIt() {
        // As closing the welcome window before the apps are found does.
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        #expect(!state.hasScanned)
        state.buildWhenScanned(style: .alphabetical)
        #expect(!state.hasGridFile, "no empty layout")
        state.catalogScanned(["B", "A"].map(installed))
        #expect(state.hasScanned && state.hasGridFile)
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        state.catalogScanned(["B", "A", "C"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"], "built once, then reconciled as usual")
    }

    @Test func theFirstLayoutFitsTheDisplayAndARebuildKeepsTheSize() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        // A wide display's page area.
        state.drag.pagerSize = CGSize(width: 3344, height: 1270)
        state.buildWhenScanned(style: .alphabetical)
        state.catalogScanned(["B", "A"].map(installed))
        #expect((state.grid.rows, state.grid.columns) == (6, 12))
        state.resize(rows: 4, columns: 5)
        state.build(style: .byCategory)
        #expect((state.grid.rows, state.grid.columns) == (4, 5), "a rebuild keeps the size chosen")
    }

    @Test func aWaitingBuildGivesWayToALayoutChosenMeanwhile() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.buildWhenScanned(style: .alphabetical)
        let chosen = Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: "com.test.B", path: "/Applications/B.app", name: "B"))])])
        state.replaceGrid(chosen) // an import or a grid file
        state.catalogScanned(["B", "A"].map(installed))
        #expect(state.grid.pages[0].items.first?.title == "B")
        #expect(state.grid.allApps.map(\.name) == ["B", "A"], "the chosen layout still receives the completed scan")
    }
}

@Suite struct GridHitTests {
    /// An icon in an edge column, picked up and moved a few points (a drag starts after 6),
    /// isn't in the zone that flips the page; past the side of the grid always is.
    @Test(arguments: [(70.0, 202.0), (66.8, 92.8), (33.2, 55.3), (36.0, 40.0), (70.0, 0.0)])
    func theEdgeZoneStopsShortOfAnEdgeIconsSlot(preferred: CGFloat, cellWidth: CGFloat) {
        let zone = AppState.edgeZone(preferred, cellWidth: cellWidth)
        #expect(zone >= 0 && zone <= preferred)
        #expect(cellWidth / 2 - zone >= AppState.edgeSlotMargin || zone == 0)
        if cellWidth >= 2 * (preferred + AppState.edgeSlotMargin) { #expect(zone == preferred, "a roomy grid keeps it") }
    }

    @Test func anUnmeasuredGridHasNoDropTarget() {
        let layout = GridLayout(size: .zero, rows: 5, columns: 7)
        #expect(layout.cellIndex(at: .zero) == nil)
    }

    @Test func aCollapsedGridHasNoDropTarget() {
        for size in [CGSize(width: 0, height: 500), CGSize(width: 700, height: 0)] {
            let layout = GridLayout(size: size, rows: 5, columns: 7)
            #expect(layout.cellIndex(at: .zero) == nil)
        }
    }

    @Test func pointsBeyondTheSidesStillReachTheEdgeCells() {
        let layout = GridLayout(size: CGSize(width: 700, height: 500), rows: 5, columns: 7)
        #expect(layout.cellIndex(at: CGPoint(x: -100, y: 150)) == 7)
        #expect(layout.cellIndex(at: CGPoint(x: 800, y: 150)) == 13)
        #expect(layout.cellIndex(at: CGPoint(x: 50, y: -100)) == nil)
    }
}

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
    private func twoPages() -> AppState {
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

@MainActor @Suite struct LayoutOpenQueueTests {
    @Test func everyFileWaitsForThePreviousLoadIncludingFilesOpenedBeforeTheScan() {
        let urls = ["A", "B", "C"].map { URL(fileURLWithPath: "/tmp/\($0).launchgrid") }
        var opened: [URL] = []
        var completions: [@MainActor () -> Void] = []
        var emptyCalls = 0
        let queue = LayoutOpenQueue(open: { url, finished in
            opened.append(url)
            completions.append(finished)
        }, onEmpty: { emptyCalls += 1 })

        queue.enqueue(Array(urls.prefix(2)))
        #expect(opened.isEmpty)
        queue.becomeReady()
        #expect(opened == [urls[0]])
        queue.enqueue([urls[2]])
        #expect(opened == [urls[0]], "a second Finder event waits for the active load")
        completions[0]()
        #expect(opened == Array(urls.prefix(2)))
        #expect(emptyCalls == 0)
        completions[1]()
        #expect(opened == urls)
        #expect(emptyCalls == 0)
        completions[2]()
        #expect(emptyCalls == 1, "the welcome window is considered after all files finish")
    }
}

@MainActor @Suite(.tempDir) struct LayoutReplacementTests {
    @Test func aCustomizedEmptyLayoutNeedsConfirmationBeforeImport() {
        let state = makeState()
        state.apply { $0.setPageTitle(0, "Work") }
        state.newPage()

        #expect(state.grid.allApps.isEmpty)
        #expect(state.grid.pages.count == 2)
        #expect(AppDelegate.shouldConfirmReplacingLayout(state))
    }

    @Test func welcomeChoicesDoNotPromptBeforeTheFirstLayout() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.catalogScanned([installed("A")])
        state.chooseApps(include: [], exclude: [installed("A")])

        #expect(state.grid.removedBundleIDs.contains("com.test.A"))
        #expect(!AppDelegate.shouldConfirmReplacingLayout(state))
    }
}

@MainActor @Suite(.tempDir) struct LoadProblemTests {
    func load(_ contents: String) throws -> AppState {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data(contents.utf8).write(to: url)
        return AppState(prefs: testPreferences(), store: GridStore(url: url))
    }

    @Test func newerFormatIsKeptAndExplained() throws {
        let state = try load(#"{"version": 99, "pages": []}"#)
        let problem = try #require(state.loadProblem)
        #expect(problem.backup.lastPathComponent.hasPrefix("grid.newer-"))
        #expect(FileManager.default.fileExists(atPath: problem.backup.path))
        #expect(!state.hasGridFile)
    }

    @Test func sizeChosenBeforeTheFirstLayoutIsSaved() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let state = AppState(prefs: testPreferences(), store: store)
        state.resize(rows: 6, columns: 9)
        #expect(state.saveNow())
        let again = AppState(prefs: testPreferences(), store: store)
        #expect(again.grid.rows == 6 && again.grid.columns == 9)
        #expect(!again.hasGridFile, "the welcome window still comes up")
    }

    @Test func corruptFileIsSetAside() throws {
        let state = try load("not json")
        #expect(state.loadProblem?.backup.lastPathComponent.hasPrefix("grid.corrupt-") == true)
    }

    @Test func partlyReadableBackupIsNotSilentlyRestored() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try Data("not json".utf8).write(to: store.url)
        let backup = #"{"pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}, {"type": "app", "app": {"name": "Missing path"}}]}]}"#
        try Data(backup.utf8).write(to: store.backupURL)

        let state = AppState(prefs: testPreferences(), store: store)
        #expect(!state.hasGridFile)
        #expect(state.recoveryNotice == nil)
        #expect(state.loadProblem?.message.contains("previous-save backup") == true)
        // Set aside where the message says, so the next saves' backups can't replace it.
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        let aside = try #require(files.first { $0.hasPrefix("grid.partial-backup-") })
        #expect(state.loadProblem?.message.contains(aside) == true)
        let kept = dir.appendingPathComponent(aside)
        #expect(try String(contentsOf: kept, encoding: .utf8) == backup)

        state.apply { $0.appendAtEnd([.app(AppRef(bundleID: "b", path: "/Applications/B.app", name: "B"))]) }
        #expect(state.saveNow())
        state.apply { $0.appendAtEnd([.app(AppRef(bundleID: "c", path: "/Applications/C.app", name: "C"))]) }
        #expect(state.saveNow())
        #expect(try String(contentsOf: kept, encoding: .utf8) == backup)
    }

    @Test(arguments: [
        #"{"version": 1, "pages": null}"#,
        #"{"version": 1, "pages": [{"items": null}]}"#,
        #"{"version": 1, "pages": [{"items": [{"type": "folder", "folder": {"apps": null}}]}]}"#,
    ])
    func nullLayoutListsRestoreTheBackupInsteadOfStartingAnEmptyLayout(contents: String) throws {
        let first = makeState(["A"])
        #expect(first.saveNow())
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        #expect(first.saveNow())
        try Data(contents.utf8).write(to: first.store.url)

        let recovered = AppState(prefs: testPreferences(), store: first.store)
        #expect(recovered.grid.allApps.map(\.title) == ["A"])
        #expect(recovered.hasGridFile)
        #expect(recovered.recoveryNotice != nil)
        #expect(recovered.saveNow())
        #expect(try recovered.store.load().allApps.map(\.title) == ["A"])
    }

    @Test func aPartlyReadableLayoutIsCopiedAsideAndExplained() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}, {"type": "app", "app": {"name": "Nor this"}}]}], "removedBundleIDs": []}"#
        let state = try load(original)
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.loadProblem == nil)
        let notice = try #require(state.recoveryNotice)
        #expect(notice.message.hasPrefix("2 entries"))
        #expect(notice.file.lastPathComponent.hasPrefix("grid.partial-"))
        #expect(try String(contentsOf: notice.file, encoding: .utf8) == original, "the file as it was")
    }

    @Test func aPartlyReadableLayoutThatCantBeCopiedIsExplainedAtLaunchAndKept() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}, {"type": "app", "app": {"name": "Nor this"}}]}], "removedBundleIDs": []}"#
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data(original.utf8).write(to: url)
        // No copy can be made beside it.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.hasGridFile, "so the welcome window, which tells of load problems, stays shut")
        let notice = try #require(state.recoveryNotice, "told at launch instead")
        #expect(notice.message.hasPrefix("2 entries"))
        #expect(notice.file == url)
        #expect(!state.saveNow(reportingFailure: false), "recovery blocked saves even before an edit")
        #expect(state.lastSaveError?.localizedDescription == notice.message)
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        #expect(!state.saveNow(reportingFailure: false))
        #expect(state.lastSaveError?.localizedDescription == notice.message, "a save says why, not that the file couldn't be read")
        #expect(try String(contentsOf: url, encoding: .utf8) == original)
    }

    @Test func aPartlyReadableLayoutIsWrittenBackSoTheNextLaunchDoesNotAskAgain() throws {
        let original = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"name": "No path"}}]}], "removedBundleIDs": []}"#
        let first = try load(original)
        #expect(first.recoveryNotice != nil)
        first.saveNow() // as the save `init` schedules does, unchanged since
        #expect(try GridStore.decodeCountingSkipped(Data(contentsOf: first.store.url)).skipped == 0)
        let next = AppState(prefs: testPreferences(), store: first.store)
        #expect(next.recoveryNotice == nil)
        #expect(next.loadProblem == nil)
        #expect(next.grid.allApps.map(\.title) == ["A"])
    }

    @Test func aJSONObjectWithoutPagesIsNotAnEmptyLayout() throws {
        // As a damaged file or another app's JSON: set aside, never read as an empty grid.
        let state = try load("{}")
        #expect(state.loadProblem?.backup.lastPathComponent.hasPrefix("grid.corrupt-") == true)
        #expect(throws: GridFileError.self) { try GridStore.decode(Data(#"{"rows": 5}"#.utf8)) }
        #expect(try GridStore.decode(Data(#"{"pages": []}"#.utf8)).allApps.isEmpty, "exclusions only")
    }

    @Test func savesKeepThePreviousOneToRestoreFromWhenTheLastIsUnreadable() throws {
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        #expect(try first.store.loadBackup().allApps.map(\.title) == ["A"], "the save before last")

        try Data().write(to: first.store.url) // as a power cut right after writing can leave it
        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.grid.allApps.map(\.title) == ["A"])
        #expect(state.hasGridFile)
        #expect(state.loadProblem == nil)
        let notice = try #require(state.recoveryNotice)
        #expect(notice.file.lastPathComponent.hasPrefix("grid.corrupt-"))
        #expect(FileManager.default.fileExists(atPath: notice.file.path))
    }

    @Test func aSymlinkedLayoutIsRecoveredBesideTheFileItPointsAt() throws {
        // As a dotfiles repository can hold it: the layout lives elsewhere, linked from here.
        let real = TempDir.url.appendingPathComponent("dotfiles/grid.json")
        try FileManager.default.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let link = TempDir.url.appendingPathComponent("grid.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        try Data().write(to: real)

        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.grid.allApps.map(\.title) == ["A"], "restored from the backup beside the real file")
        let notice = try #require(state.recoveryNotice)
        #expect(notice.file.deletingLastPathComponent().lastPathComponent == "dotfiles")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path, "the link stays")
        state.saveNow()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try GridStore(url: real).load().allApps.map(\.title) == ["A"])
    }

    @Test func aLayoutRestoredFromTheBackupIsWrittenBackWithoutWaitingForAChange() async throws {
        let first = makeState(["A"])
        first.saveNow()
        let a = try #require(first.grid.allApps.first)
        first.apply { $0.rename(a.id, to: "Renamed") }
        first.saveNow()
        try Data().write(to: first.store.url)

        let state = AppState(prefs: testPreferences(), store: first.store)
        #expect(state.recoveryNotice != nil)
        #expect(!state.store.exists, "the unreadable file was set aside")
        // Not a fixed wait: other tests running alongside keep the main actor busy.
        for _ in 0..<50 where !state.store.exists { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try state.store.load().allApps.map(\.title) == ["A"])
    }

    @Test func theBackupIsRefreshedAtTheFirstSaveOfARunNotAtEveryOne() throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "B") }
        state.saveNow()
        state.apply { $0.rename(a.id, to: "C") }
        state.saveNow()
        #expect(try state.store.loadBackup().allApps.map(\.title) == ["A"], "kept: refreshed less often")
        let next = AppState(prefs: testPreferences(), store: state.store)
        next.apply { $0.rename(a.id, to: "D") }
        next.saveNow()
        #expect(try next.store.loadBackup().allApps.map(\.title) == ["C"], "a new run refreshes it at once")
    }

    @Test func theBackupIsRefreshedAgainOnceTheIntervalHasPassed() throws {
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let writer = LayoutWriter(store: GridStore(url: TempDir.url.appendingPathComponent("grid.json"))) {
            clock.withLock { $0 }
        }
        func save(_ name: String) throws {
            if let error = writer.save(Grid(pages: [Page(items: [.app(AppRef(bundleID: nil, path: "/Applications/\(name).app", name: name))])])).error {
                throw error
            }
        }
        func backup() throws -> [String] { try writer.store.loadBackup().allApps.map(\.title) }
        try save("A")
        try save("B") // the first save to refresh it: A
        try save("C")
        clock.withLock { $0 += LayoutWriter.backupInterval - 1 }
        try save("D")
        #expect(try backup() == ["A"], "kept until the interval has passed")
        clock.withLock { $0 += 1 }
        try save("E")
        #expect(try backup() == ["D"], "then refreshed with the save before")
        try save("F")
        #expect(try backup() == ["D"])
    }
}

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

@Suite struct WatcherTests {
    @Test func missedEventsRescanEvenWhenReportedInsideABundle() {
        let deep = "/Applications/Foo.app/Contents/Resources/cache"
        let roots = ["/Applications"]
        #expect(!FolderWatcher.shouldRescan([deep], flags: [0], roots: roots))
        for flag in [kFSEventStreamEventFlagMustScanSubDirs,
                     kFSEventStreamEventFlagUserDropped,
                     kFSEventStreamEventFlagKernelDropped,
                     kFSEventStreamEventFlagEventIdsWrapped] {
            #expect(FolderWatcher.shouldRescan([deep], flags: [FSEventStreamEventFlags(flag)], roots: roots))
        }
    }

    @Test(arguments: ["app", "APP", "App"])
    func bundleFilteringMatchesTheScannersExtensionRules(ext: String) {
        let app = "/Applications/Foo.\(ext)"
        #expect(FolderWatcher.isRelevant(app, roots: ["/Applications"]))
        #expect(FolderWatcher.isRelevant(app + "/Contents", roots: ["/Applications"]))
        #expect(!FolderWatcher.isRelevant(app + "/Contents/Resources", roots: ["/Applications"]))
        #expect(!FolderWatcher.isRelevant(app + "/Contents/Resources"))
        // Nested bundles are still scanned; their Contents updates must not be rejected
        // as plain folders beyond the depth limit.
        let nested = "/Applications/Tools/Foo.\(ext)"
        #expect(FolderWatcher.isRelevant(nested + "/Contents", roots: ["/Applications"]))
        #expect(!FolderWatcher.isRelevant(nested + "/Contents/Resources", roots: ["/Applications"]))
        // A scan root explicitly inside a bundle still gets its own changes.
        #expect(FolderWatcher.isRelevant(app + "/Contents/Applications", roots: [app + "/Contents/Applications"]))
    }

    @Test func ignoresChangesDeepInsideBundles() {
        #expect(FolderWatcher.isRelevant("/Applications/"))
        #expect(FolderWatcher.isRelevant("/Applications/Utilities/"))
        #expect(FolderWatcher.isRelevant("/Applications/Foo.app/"))
        #expect(FolderWatcher.isRelevant("/Applications/Foo.app/Contents/"))
        #expect(!FolderWatcher.isRelevant("/Applications/Foo.app/Contents/Resources/"))
        #expect(!FolderWatcher.isRelevant("/Applications/Foo.app/Contents/Frameworks/X.framework/Versions/A/"))
        let roots = ["/Users/me/Downloads", "/Applications"]
        #expect(FolderWatcher.isRelevant("/Users/me/Downloads/", roots: roots))
        #expect(FolderWatcher.isRelevant("/Users/me/Downloads/Tools/Old/", roots: roots), "the deepest folder the scan lists")
        #expect(!FolderWatcher.isRelevant("/Users/me/Downloads/a/b/c/", roots: roots), "deeper than the scan reads")
        #expect(!FolderWatcher.isRelevant("/Users/me/Downloads/project/.git/objects/", roots: roots))
        #expect(FolderWatcher.isRelevant("/Users/me/Downloads/Tools/Foo.app/", roots: roots))
        #expect(!FolderWatcher.isRelevant("/Users/me/Downloads/a/b/c/Foo.app/", roots: roots), "not scanned there")
        #expect(FolderWatcher.isRelevant("/private/elsewhere/x/y/z/", roots: roots), "outside the roots: rescan to be safe")
        let xcode = ["/Applications/Xcode.app/Contents/Applications"]
        #expect(FolderWatcher.isRelevant("/Applications/Xcode.app/Contents/Applications/", roots: xcode))
        #expect(FolderWatcher.isRelevant("/Applications/Xcode.app/Contents/Applications/Instruments.app/Contents/", roots: xcode))
        #expect(!FolderWatcher.isRelevant("/Applications/Xcode.app/Contents/Applications/Instruments.app/Contents/Resources/", roots: xcode))
    }

    @MainActor @Test func aFolderCreatedAfterWatchingStartsIsNoticed() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let later = dir.appendingPathComponent("Applications").path
        var changes = 0
        let watcher = FolderWatcher(paths: [later], latency: 0.1) { changes += 1 }
        #expect(watcher.paths == [later])
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.createDirectory(atPath: later, withIntermediateDirectories: false)
        for _ in 0..<30 where changes == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(changes > 0, "creating ~/Applications, say, is noticed without waiting for the periodic rescan")
        _ = watcher
    }

    @MainActor @Test func installingAndUpdatingAnAppTriggerScans() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("lg-watch-\(UUID().uuidString)")
        let root = dir.appendingPathComponent("Applications")
        let staging = dir.appendingPathComponent("Staging")
        let stagedApp = staging.appendingPathComponent("New.app")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: stagedApp.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.new"])
            .write(to: stagedApp.appendingPathComponent("Contents/Info.plist"))
        defer { try? fm.removeItem(at: dir) }

        var scans: [AppScanner.ScanResult] = []
        let watcher = FolderWatcher(paths: [root.path], latency: 0.1) {
            scans.append(AppScanner.scanReporting(roots: [root]))
        }
        try await Task.sleep(for: .milliseconds(300))
        try fm.moveItem(at: stagedApp, to: root.appendingPathComponent("New.app"))
        for _ in 0..<50 where !scans.contains(where: { $0.apps.contains { $0.bundleID == "com.test.new" } }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(scans.contains { $0.apps.contains { $0.bundleID == "com.test.new" } },
                "a completed app moved into a watched folder must appear in the next scan")

        scans.removeAll()
        let installedPlist = root.appendingPathComponent("New.app/Contents/Info.plist")
        try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.updated"])
            .write(to: installedPlist)
        for _ in 0..<50 where !scans.contains(where: { $0.apps.contains { $0.bundleID == "com.test.updated" } }) {
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(scans.contains { $0.apps.contains { $0.bundleID == "com.test.updated" } },
                "rewriting Info.plist must make the next scan read the updated bundle")
        _ = watcher
    }
}

@Suite struct IconTests {
    @Test(.timeLimit(.minutes(1))) func anOlderRenderCannotReplaceARegeneratedIcon() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        let plist = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict><key>CFBundleVersion</key><string>1</string></dict></plist>".utf8).write(to: plist)
        defer { try? FileManager.default.removeItem(at: dir) }

        let draws = OSAllocatedUnfairLock(initialState: 0)
        let finished = OSAllocatedUnfairLock(initialState: 0)
        let releaseOld = DispatchSemaphore(value: 0)
        defer { releaseOld.signal() }
        let icons = IconProvider(beforeCaching: { _ in
            let ordinal = draws.withLock { $0 += 1; return $0 }
            if ordinal == 1 { releaseOld.wait() }
        }, afterDrawing: { _ in finished.withLock { $0 += 1 } })
        icons.prewarm([app.path])
        while draws.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }

        try Data("<plist><dict><key>CFBundleVersion</key><string>2</string></dict></plist>".utf8).write(to: plist)
        await icons.regenerate([app.path])
        #expect(icons.cached(app.path) != nil, "the new icon is ready before the old draw finishes")
        releaseOld.signal()
        while finished.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(icons.dropStale([app.path]).isEmpty, "the old render did not replace the new version")
        #expect(icons.cached(app.path) != nil)
    }

    @Test func iconsOfAppsUpdatedInPlaceAreDropped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        let plist = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict/></plist>".utf8).write(to: plist)
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = IconProvider()
        _ = await icons.icon(app.path)
        #expect(icons.cached(app.path) != nil)
        #expect(icons.dropStale([app.path]).isEmpty, "unchanged")

        try Data("<plist><dict><key>CFBundleVersion</key><string>2</string></dict></plist>".utf8).write(to: plist)
        #expect(icons.dropStale([app.path]) == [app.path])
        #expect(icons.cached(app.path) == nil)
    }

    @Test func iconResourceChangesWithoutAVersionBumpAreDropped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let icon = app.appendingPathComponent("Contents/Resources/Foo.icns")
        try FileManager.default.createDirectory(at: icon.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict><key>CFBundleIconFile</key><string>Foo</string></dict></plist>".utf8).write(to: plist)
        try Data("icon-one".utf8).write(to: icon)
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = IconProvider()
        _ = await icons.icon(app.path)
        #expect(icons.dropStale([app.path]).isEmpty)
        try Data("icon-two".utf8).write(to: icon) // same length, same Info.plist
        #expect(icons.dropStale([app.path]) == [app.path])
    }

    @Test func assetCatalogChangesWithoutAVersionBumpAreDropped() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let assets = app.appendingPathComponent("Contents/Resources/Assets.car")
        try FileManager.default.createDirectory(at: assets.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict><key>CFBundleIconName</key><string>AppIcon</string></dict></plist>".utf8).write(to: plist)
        try Data("asset-one".utf8).write(to: assets)
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = IconProvider()
        _ = await icons.icon(app.path)
        #expect(icons.dropStale([app.path]).isEmpty)
        try Data("asset-two".utf8).write(to: assets)
        #expect(icons.dropStale([app.path]) == [app.path])

        // A rebuilt catalog keeps its header: only bytes past the first 80 differ.
        let header = Data(repeating: 0x41, count: 4096)
        try (header + Data("old".utf8)).write(to: assets)
        _ = await icons.icon(app.path)
        #expect(icons.dropStale([app.path]).isEmpty)
        try (header + Data("new".utf8)).write(to: assets)
        #expect(icons.dropStale([app.path]) == [app.path])
    }

    /// A large asset catalog is sampled, not read whole on every scan: a rebuild that changes
    /// its start, its end or the blocks between still shows.
    @Test func aLargeIconFileIsSampledAtItsStartEndAndBetween() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)-Assets.car")
        defer { try? FileManager.default.removeItem(at: url) }
        let size = 8 * 1024 * 1024
        var bytes = Data(repeating: 0x41, count: size)
        try bytes.write(to: url)
        let original = try #require(IconProvider.fingerprint(url))
        #expect(IconProvider.fingerprint(url) == original)
        for offset in [10, 128 * 1024 + (size - 256 * 1024) / 2 + 5, size - 3] {
            bytes[offset] = 0x42
            try bytes.write(to: url)
            #expect(IconProvider.fingerprint(url) != original, "a change at \(offset)")
            bytes[offset] = 0x41
        }
        try bytes.write(to: url)
        #expect(IconProvider.fingerprint(url) == original)
        try (bytes + Data([0])).write(to: url)
        #expect(IconProvider.fingerprint(url) != original, "a different size")
    }
}

@MainActor @Suite(.tempDir) struct ChooseAppsTests {
    @Test func firstRunChoiceIsRememberedByTheBuild() {
        let dir = TempDir.url
        let state = AppState(prefs: testPreferences(), store: GridStore(url: dir.appendingPathComponent("grid.json")))
        state.catalogScanned(["A", "B", "C"].map(installed))
        #expect(state.includedPaths.count == 3)

        state.chooseApps(include: [], exclude: [installed("B")])
        #expect(!state.hasGridFile, "choosing alone doesn't create a layout")
        #expect(state.grid.allApps.isEmpty)
        #expect(state.includedPaths == ["/Applications/A.app", "/Applications/C.app"])

        state.build(style: .alphabetical)
        #expect(state.grid.allApps.map(\.name) == ["A", "C"])
        state.build(style: .byCategory)
        #expect(state.grid.allApps.map(\.name) == ["A", "C"], "rebuilds keep the exclusions")
        #expect(state.grid.removedBundleIDs == ["com.test.B"])
    }

    @Test func resizingBeforeTheFirstLayoutIsNotUndoneAfterIt() {
        let dir = TempDir.url
        let state = AppState(prefs: testPreferences(), store: GridStore(url: dir.appendingPathComponent("grid.json")))
        state.catalogScanned(["A", "B"].map(installed))
        state.resize(rows: 4, columns: 6)
        #expect(!state.canUndo)

        state.build(style: .alphabetical)
        #expect(state.grid.rows == 4 && state.grid.columns == 6)
        #expect(!state.canUndo, "nothing to go back to before the first layout")
        state.undo()
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
    }

    @Test func addingAppsBeforeTheFirstLayoutOnlyIncludesThem() {
        let dir = TempDir.url
        let state = AppState(prefs: testPreferences(), store: GridStore(url: dir.appendingPathComponent("grid.json")))
        state.catalogScanned(["A", "B", "C"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B"), installed("C")])

        state.addApps([installed("B")])
        #expect(state.grid.allApps.isEmpty, "one app alone isn't the layout")
        #expect(!state.hasGridFile)
        _ = state.saveNow()
        #expect(!state.hasGridFile, "nor once saved")
        state.build(style: .alphabetical)
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
    }

    @Test func actionsMadeBeforeTheFirstLayoutGoOnIt() {
        let dir = TempDir.url
        let state = AppState(prefs: testPreferences(), store: GridStore(url: dir.appendingPathComponent("grid.json")))
        state.catalogScanned(["A", "B"].map(installed))
        let shown = Action(name: "Shown", kind: .openURL(template: "https://example.com"))
        let hidden = Action(name: "Hidden", kind: .openURL(template: "https://example.org"), showsOnGrid: false)
        state.saveAction(shown)
        state.saveAction(hidden)
        #expect(!state.hasGridFile)

        state.build(style: .alphabetical)
        #expect(state.grid.pages.flatMap(\.items).map(\.title) == ["A", "B", "Shown"])
        #expect(state.grid.hiddenActions.map(\.name) == ["Hidden"])
    }

    /// Quitting before the welcome window builds the layout keeps them, and the next launch
    /// still offers that window rather than taking them for a layout.
    @Test func actionsMadeBeforeTheFirstLayoutAreSavedForIt() {
        let dir = TempDir.url
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let state = AppState(prefs: testPreferences(), store: store)
        state.catalogScanned(["A", "B"].map(installed))
        state.saveAction(Action(name: "Shown", kind: .openURL(template: "https://example.com")))
        #expect(state.saveNow())
        #expect(store.exists, "the action is written")

        let next = AppState(prefs: testPreferences(), store: store)
        #expect(!next.hasGridFile, "the welcome window still opens")
        #expect(next.grid.allActions.map(\.name) == ["Shown"])
        next.catalogScanned(["A", "B"].map(installed))
        next.build(style: .alphabetical)
        #expect(next.grid.pages.flatMap(\.items).map(\.title) == ["A", "B", "Shown"])
    }

    @Test func removingAnOpenFoldersLastItemFocusesTheFoldersSlot() throws {
        let x = installed("X").makeRef()
        let folder = Folder(name: "F", apps: [x])
        let state = makeState()
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [
            .app(installed("A").makeRef()), .app(installed("B").makeRef()), .folder(folder), .app(installed("C").makeRef()),
        ])]))
        state.openFolder(folder.id)
        state.focusIndex = 0
        state.remove([x.id]) // ⌃Return › Remove from Grid, not ⌫
        #expect(state.openFolderID == nil)
        #expect(state.focusIndex == 2)
        #expect(state.currentItems[2].title == "C")
    }

    @Test func rebuildingKeepsActionsOnPagesInFoldersAndSearchOnly() {
        let state = makeState(["A"])
        state.catalogScanned(["A", "B"].map(installed))
        let shown = Action(name: "Shown", kind: .openURL(template: "https://example.com"))
        let inFolder = Action(name: "Filed", kind: .openURL(template: "https://example.net"))
        let hidden = Action(name: "Hidden", kind: .openURL(template: "https://example.org"), showsOnGrid: false)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [
            .app(installed("A").makeRef()), .action(shown),
            .folder(Folder(name: "F", items: [.app(installed("B").makeRef()), .action(inFolder)])),
        ])], hiddenActions: [hidden]))
        #expect(state.hasGridFile)

        state.build(style: .alphabetical)
        #expect(Set(state.grid.allActions.map(\.name)) == ["Shown", "Filed", "Hidden"])
        #expect(state.grid.hiddenActions.map(\.name) == ["Hidden"])
        #expect(state.grid.allApps.map(\.name).sorted() == ["A", "B"])
    }

    @Test func loadingAGridFileBringsOnlyItsOwnActions() {
        let state = makeState(["A"])
        state.saveAction(Action(name: "Old", kind: .openURL(template: "https://example.com")))
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(installed("A").makeRef())])]))
        #expect(state.grid.allActions.isEmpty)
    }

    @Test func theExcludedCountIsOfInstalledAppsOffTheGrid() {
        let state = makeState(["A"])
        state.catalogScanned(["A", "B", "C"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B")])
        var g = state.grid
        // An exclusion outliving its app, and a path entry beside its bundle ID, aren't apps to count.
        g.removedBundleIDs.formUnion(["com.test.Deleted", "/Applications/B.app"])
        state.apply { $0 = g }
        #expect(state.excludedApps.map(\.name) == ["B"])
    }

    @Test func changingTheChoiceLaterIsOneUndoStep() {
        let state = makeState(["A", "B"])
        state.catalogScanned(["A", "B", "C"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"])

        state.chooseApps(include: [], exclude: [installed("A"), installed("C")])
        #expect(state.grid.allApps.map(\.name) == ["B"])
        #expect(state.includedPaths == ["/Applications/B.app"])
        state.catalogScanned(["A", "B", "C"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["B"], "scans don't bring them back")

        state.chooseApps(include: [installed("C")], exclude: [])
        #expect(state.grid.allApps.map(\.name) == ["B", "C"])
        state.undo()
        #expect(state.grid.allApps.map(\.name) == ["B"])
    }

    @Test func aDeletedAppDoesNotBecomeTheCopyBesideIt() {
        let xcode = InstalledApp(bundleID: "com.test.xcode", path: "/Applications/LGTestXcode.app", name: "LGTestXcode")
        let beta = InstalledApp(bundleID: "com.test.xcode", path: "/Applications/LGTestXcode-beta.app", name: "LGTestXcode-beta")
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        state.catalogScanned([installed("A"), xcode])
        state.apply { $0.appendAtEnd([.app(xcode.makeRef())]) }
        state.catalogScanned([installed("A"), xcode, beta])
        state.catalogScanned([installed("A"), beta]) // Xcode deleted
        #expect(state.grid.allApps.map(\.name) == ["A"])
        #expect(state.missingApps == [beta])
    }

    @Test func copiesSharingABundleIDAreChosenSeparately() {
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        let state = makeState(["A"])
        state.catalogScanned([installed("A"), xcode, beta])
        #expect(state.selectableApps.count == 3, "one row per copy")
        #expect(state.grid.allApps.map(\.name) == ["A", "Xcode", "Xcode-beta"])

        state.chooseApps(include: [], exclude: [beta])
        #expect(state.grid.allApps.map(\.name) == ["A", "Xcode"])
        #expect(state.grid.removedBundleIDs == [beta.path])
        state.catalogScanned([installed("A"), xcode, beta])
        #expect(state.grid.allApps.map(\.name) == ["A", "Xcode"], "scans keep only the beta out")

        state.chooseApps(include: [beta], exclude: [])
        #expect(state.grid.allApps.map(\.name) == ["A", "Xcode", "Xcode-beta"])
        #expect(state.grid.removedBundleIDs.isEmpty)
    }

    @Test func includingOneCopyOfAnExcludedBundleIDKeepsTheOtherOut() {
        let xcode = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
        let beta = InstalledApp(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        let state = makeState(["A"])
        // A layout from before per-copy exclusions excluded the bundle ID, so both copies.
        var g = state.grid
        g.removedBundleIDs = ["com.apple.dt.Xcode"]
        state.replaceGrid(g)
        state.catalogScanned([installed("A"), xcode, beta])
        #expect(state.grid.allApps.map(\.name) == ["A"])
        state.chooseApps(include: [xcode], exclude: [])
        #expect(state.grid.allApps.map(\.name) == ["A", "Xcode"])
        #expect(state.grid.removedBundleIDs == [beta.path])
    }
}

@Suite struct LaunchFallbackTests {
    let xcode = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Applications/Xcode.app", name: "Xcode")
    let beta = AppRef(bundleID: "com.apple.dt.Xcode", path: "/Volumes/Ext/Xcode-beta.app", name: "Xcode-beta")

    func grid(_ apps: AppRef...) -> Grid {
        Grid(rows: 5, columns: 7, pages: [Page(items: apps.map(GridItem.app))])
    }

    @Test func aMovedAppIsFollowed() {
        let moved = AppRef(bundleID: "com.test.A", path: "/Applications/A.app", name: "A")
        #expect(AppState.followsLaunch(to: "/Users/x/Applications/A.app", of: moved, in: grid(moved, xcode),
                                       isReachable: { _ in true }, pathExists: { _ in false }))
    }

    @Test func aTileDoesNotTakeOverAnotherTilesCopy() {
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(xcode, beta),
                                        isReachable: { _ in true }, pathExists: { _ in false }),
                "a copy already represented by another tile must not take over this tile")
    }

    @Test func aMissingTileDoesNotLaunchAnotherCopy() {
        #expect(Launcher.shouldRejectFallback(xcode.path, from: beta.path,
                                              knownPaths: [xcode.path], otherTilePaths: [xcode.path]))
        #expect(Launcher.shouldRejectFallback(xcode.path, from: beta.path),
                "a different bundle filename may be another copy even when it has no tile")
        #expect(!Launcher.shouldRejectFallback("/Users/x/Applications/Xcode-beta.app", from: beta.path),
                "moving the same bundle to another folder still permits the fallback")
        #expect(Launcher.shouldRejectFallback("/Users/x/Applications/Xcode-beta.app", from: beta.path,
                                              otherTilePaths: ["/Users/x/Applications/Xcode-beta.app"]))
    }

    @Test func aMissingTileDoesNotLaunchAnAlreadyKnownCopyWithTheSameName() {
        let original = "/Applications/Editor.app"
        let existingCopy = "/Users/x/Applications/Editor.app"
        #expect(Launcher.shouldRejectFallback(existingCopy, from: original,
                                              knownPaths: [original, existingCopy]))
        #expect(!Launcher.shouldRejectFallback(existingCopy, from: original,
                                               knownPaths: [original]),
                "a copy first seen after the old path disappeared can be a move")
    }

    @Test func anExcludedCopyIsNeverALaunchFallback() {
        let original = "/Applications/Editor.app"
        let excluded = "/Users/x/Applications/Editor.app"
        #expect(Launcher.shouldRejectFallback(excluded, from: original, excludedPaths: [excluded]))
        let external = "/Volumes/Apps/Editor.app"
        #expect(Launcher.shouldRejectFallback(external, from: original,
                                              knownPaths: [external], excludedPaths: [external]))
    }

    @Test(.tempDir) func anAliasOfAnotherTileIsNotALaunchFallback() throws {
        let target = TempDir.url.appendingPathComponent("Elsewhere/Editor.app")
        let alias = TempDir.url.appendingPathComponent("Applications/Editor.app")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: target)
        #expect(Launcher.shouldRejectFallback(target.path, from: "/Old/Editor.app", otherTilePaths: [alias.path]))
    }

    @Test func anUnreachableOrStillPresentAppIsNotRewritten() {
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(beta),
                                        isReachable: { !$0.hasPrefix("/Volumes/Ext/") }, pathExists: { _ in false }))
        #expect(!AppState.followsLaunch(to: xcode.path, of: beta, in: grid(beta),
                                        isReachable: { _ in true }, pathExists: { _ in true }))
    }

    @Test func onlyPathsOnAnUnmountedVolumeAreUnmounted() {
        let name = "LaunchGridTest-\(UUID().uuidString)"
        #expect(Volume.unmountedVolume(for: "/Volumes/\(name)/Xcode-beta.app") == name)
        #expect(Volume.unmountedVolume(for: "/Applications/Xcode.app") == nil)
        #expect(Volume.unmountedVolume(for: "/Volumes") == nil)
    }

    @MainActor @Test func onlyOneCopyHoldsTheInstanceLock() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(AppDelegate.acquireInstanceLock(in: folder) == .acquired)
        #expect(AppDelegate.acquireInstanceLock(in: folder) == .held, "a second copy starting meanwhile hands over")
    }

    @MainActor @Test func anUnwritableLayoutFolderStillHasASingleOwner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blockedFolder = dir.appendingPathComponent("not-a-folder")
        try Data("file".utf8).write(to: blockedFolder)
        #expect(AppDelegate.acquireInstanceLock(in: blockedFolder, fallbackDirectory: dir) == .acquired)
        #expect(AppDelegate.acquireInstanceLock(in: blockedFolder, fallbackDirectory: dir) == .held)
    }

    @MainActor @Test func aFailedFallbackLockDoesNotClaimSuccess() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-lock-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let blockedFallback = dir.appendingPathComponent("not-a-folder")
        try Data("file".utf8).write(to: blockedFallback)
        let result = AppDelegate.acquireInstanceLock(in: dir, fallbackDirectory: blockedFallback)
        if case .unavailable = result {} else { Issue.record("lock failure was reported as \(result)") }
    }

    @Test func theMountedVolumesComeFromTheSystem() throws {
        let names = try #require(Volume.mountedNames())
        let urls = try #require(FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: []))
        let mounted = Set(urls.map { ($0.path as NSString).pathComponents }
            .filter { $0.count == 3 && $0[1] == "Volumes" }.map { $0[2] })
        #expect(names.isSuperset(of: mounted))
        let startup = try #require(try URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName)
        #expect(names.contains(startup), "the startup disk, linked to / from there")
    }

    @Test func aLeftoverMountPointDoesNotCountAsAMountedVolume() throws {
        let urls = [URL(fileURLWithPath: "/"), URL(fileURLWithPath: "/Volumes/Online")]
        let names = try #require(Volume.mountedNames(from: urls) { _ in "Startup" })
        #expect(names == ["Startup", "Online"])
        #expect(Volume.unmountedVolume(for: "/Volumes/Leftover/App.app", mounted: names) == "Leftover")
        #expect(Volume.unmountedVolume(for: "/Volumes/Online/App.app", mounted: names) == nil)
        #expect(!AppState.isReachable("/Volumes/Leftover/App.app", unreachableFolders: [], mountedVolumes: names))
        #expect(Volume.mountedNames(from: nil) { _ in "Startup" } == nil)
    }
}

@Suite struct LayoutExclusionTests {
    @Test(arguments: [false, true])
    func loadingOneCopyKeepsOtherCopiesExcluded(exclusionInFile: Bool) {
        let stable = InstalledApp(bundleID: "com.test.editor", path: "/Applications/Editor.app", name: "Editor")
        let beta = InstalledApp(bundleID: stable.bundleID, path: "/Applications/Editor-beta.app", name: "Editor Beta")
        let file = Grid(pages: [Page(items: [.app(stable.makeRef())])],
                        removedBundleIDs: exclusionInFile ? [stable.key] : [])
        var merged = AppState.keepingExclusions(exclusionInFile ? [] : [stable.key], in: file, installed: [stable, beta])
        #expect(!merged.isExcluded(stable))
        #expect(merged.isExcluded(beta))
        _ = Reconciler.reconcile(&merged, installed: [stable, beta], autoAdd: true)
        #expect(merged.allApps.map(\.path) == [stable.path])

        // A layout explicitly containing both copies includes both, regardless of their order.
        var both = file
        both.pages[0].items.insert(.app(beta.makeRef()), at: 0)
        let included = AppState.keepingExclusions([stable.key], in: both, installed: [stable, beta])
        #expect(included.removedBundleIDs.isEmpty)
    }

    @Test func loadingALayoutKeepsCurrentExclusionsUnlessItHasThoseApps() {
        let a = AppRef(bundleID: "com.test.A", path: "/Applications/A.app", name: "A")
        let c = AppRef(bundleID: "com.test.C", path: "/Applications/C.app", name: "C")
        var file = Grid(rows: 5, columns: 7, pages: [Page(items: [.app(a), .app(c)])])
        file.removedBundleIDs = ["com.test.D"]
        let current: Set<String> = ["com.test.B", "/Applications/Xcode-beta.app", "com.test.C"]
        let merged = AppState.keepingExclusions(current, in: file)
        #expect(merged.removedBundleIDs == ["com.test.B", "/Applications/Xcode-beta.app", "com.test.D"])
        #expect(merged.allApps.map(\.name) == ["A", "C"])
    }
}

@Suite struct IconStaleTests {
    @Test func theGenericIconOfAMissingAppIsReplacedOnceItAppears() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-\(UUID().uuidString)")
        let app = dir.appendingPathComponent("Foo.app")
        defer { try? FileManager.default.removeItem(at: dir) }

        let icons = IconProvider()
        _ = await icons.icon(app.path)
        #expect(icons.cached(app.path) != nil)
        #expect(icons.dropStale([app.path]).isEmpty, "still missing")

        let plist = app.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict/></plist>".utf8).write(to: plist)
        #expect(icons.dropStale([app.path]) == [app.path])
        await icons.renderAll([app.path])
        #expect(icons.cached(app.path) != nil)
    }
}

@MainActor @Suite(.tempDir) struct RescanTests {
    @MainActor final class Log {
        var entries: [String] = []
    }

    @Test(.timeLimit(.minutes(1))) func completionsQueuedDuringAScanRunAfterTheScanThatServesThem() async throws {
        let state = makeState()
        let scans = OSAllocatedUnfairLock(initialState: 0)
        state.scanner = { _ in
            let n = scans.withLock { $0 += 1; return $0 }
            Thread.sleep(forTimeInterval: 0.1)
            return AppScanner.ScanResult(apps: n == 1 ? [installed("A")] : [installed("A"), installed("B")])
        }
        let log = Log()
        state.rescan { log.entries.append("first saw \(state.installed.count)") }
        state.rescan { log.entries.append("second saw \(state.installed.count)") }
        state.rescan { log.entries.append("third saw \(state.installed.count)") }
        // Other suites share the main actor. Wait for completion, with the test's time
        // limit bounding a genuine hang, instead of charging their work to a short deadline.
        while log.entries.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.entries == ["first saw 1", "second saw 2", "third saw 2"])
        #expect(scans.withLock { $0 } == 2, "requests during a scan share one more")
    }
}

@MainActor @Suite(.tempDir) struct HungScanTests {
    @Test(.timeLimit(.minutes(1))) func whatWaitsForAScanThatHangsGoesAheadAndTheScanStillCounts() async throws {
        let state = makeState()
        state.scanTimeout = .milliseconds(200)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() } // cancellation must also release the background worker
        state.scanner = { _ in
            let n = scans.withLock { $0 += 1; return $0 }
            // The first hangs, as a read of a volume that stopped answering does, until released.
            if n == 1 { release.wait() }
            return AppScanner.ScanResult(apps: n == 1 ? [installed("A")] : [installed("A"), installed("B")])
        }
        let log = RescanTests.Log()
        state.rescan { log.entries.append("launch saw \(state.installed.count)") }
        state.rescan { log.entries.append("queued saw \(state.installed.count)") }
        state.rescan()
        while log.entries.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(log.entries == ["launch saw 0", "queued saw 0"], "they went ahead without it")
        // The watchdog can run before a busy background queue even starts the scan.
        while scans.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(scans.withLock { $0 } == 1, "no second scan stuck behind the same read")
        state.rescan { log.entries.append("later saw \(state.installed.count)") }
        #expect(log.entries.last == "later saw 0", "one asked for now doesn't wait either")

        // It ends after all: taken in, its waiters not run twice, and the queued scan follows.
        release.signal()
        while state.installed.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.installed.map(\.name) == ["A", "B"])
        #expect(scans.withLock { $0 } == 2)
        #expect(log.entries.count == 3)
    }
}

@MainActor @Suite(.tempDir) struct ReplaceGridTests {
    @Test(arguments: [false, true])
    func loadingALayoutDropsSelectionsInsideTheFolderItCloses(unchanged: Bool) {
        let state = makeState()
        let app = installed("A").makeRef()
        let folder = Folder(name: "Work", apps: [app])
        let other = installed("B").makeRef()
        let layout = Grid(pages: [Page(items: [.folder(folder), .app(other)])])
        state.replaceGrid(layout)
        state.openFolder(folder.id)
        state.selection = [app.id, other.id]

        var replacement = layout
        if !unchanged { replacement.pages[0].title = "Imported" }
        state.replaceGrid(replacement)

        #expect(state.openFolderID == nil)
        #expect(!state.selection.contains(app.id))
        state.remove(state.orderedSelection)
        #expect(state.grid.item(app.id) != nil)
    }

    @Test(arguments: [false, true])
    func replacingALayoutClearsFocusFromTheFolderItCloses(unchanged: Bool) {
        let state = makeState()
        let folder = Folder(name: "Work", apps: ["A", "B", "C"].map { installed($0).makeRef() })
        let layout = Grid(pages: [Page(items: [.folder(folder)])])
        state.replaceGrid(layout)
        state.openFolder(folder.id)
        state.focusIndex = 2

        var replacement = layout
        if !unchanged { replacement.pages[0].title = "Imported" }
        state.replaceGrid(replacement)

        #expect(state.openFolderID == nil)
        #expect(state.focusIndex == nil, "a closed folder's app index is not a top-level item index")
    }

    @Test func restartingWithOnlyPrunedAppsRestoresTheExistingLayout() throws {
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "My App") }
        let pageID = state.grid.pages[0].id
        state.catalogScanned([installed("B")])
        #expect(state.grid.allApps.isEmpty)
        #expect(state.grid.recentlyPruned.count == 1)
        #expect(state.saveNow())

        let reopened = AppState(prefs: state.prefs, store: state.store)
        #expect(reopened.hasGridFile, "a temporarily empty layout is not a first launch")
        reopened.catalogScanned([installed("A"), installed("B")])
        #expect(reopened.grid.allApps.map(\.id) == [a.id])
        #expect(reopened.grid.allApps.map(\.title) == ["My App"])
        #expect(reopened.grid.pages[0].id == pageID)
    }

    @Test func replacingAnEmptyGridDropsItsRedoHistory() {
        let state = makeState()
        state.newPage()
        state.undo()
        #expect(state.canRedo)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(installed("A").makeRef())])]))
        #expect(!state.canRedo)
        state.redo()
        #expect(state.grid.allApps.map(\.name) == ["A"], "redo must not bring back the empty grid")
    }
}

@MainActor @Suite(.tempDir) struct FocusContinuityTests {
    @Test func aRescanKeepsFocusOnTheSameApp() throws {
        let state = makeState(["A", "B", "C"])
        state.prefs.autoAddApps = false
        state.focusIndex = 1
        let focused = state.grid.allApps[1].id
        state.catalogScanned([installed("B"), installed("C")],
                             outside: AppState.OutsideRead(checked: [installed("A").path]),
                             disk: DiskState(mountedVolumes: []))
        #expect(state.currentItems.map(\.title) == ["B", "C"])
        let index = try #require(state.focusIndex)
        #expect(state.currentItems[index].id == focused)
    }

    @Test func sortingAndUndoKeepFocusOnTheSameApp() throws {
        let state = makeState(["C", "A", "B"])
        let focused = state.grid.allApps[0].id
        state.focusIndex = 0
        state.sortCurrentPage()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
        state.undo()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
        state.redo()
        #expect(state.currentItems[try #require(state.focusIndex)].id == focused)
    }

    @Test func removingAnEarlierSearchResultKeepsTheFocusedResult() throws {
        let state = makeState(["App A", "App B", "App C"])
        let focused = state.grid.allApps[1].id
        state.query = "App"
        state.focusIndex = 1
        state.remove([state.grid.allApps[0].id])
        #expect(state.searchResults[try #require(state.focusIndex)].id == focused)
    }

    @Test func removingAnEarlierFolderAppKeepsFocusVisibleAcrossPages() throws {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])]))
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 28
        state.remove([refs[0].id])
        #expect(state.openFolder?.apps[try #require(state.focusIndex)].id == refs[28].id)
        #expect(state.folderPage == 0, "the focused app moved to the previous folder page")
    }

    @Test func removingTheFocusedAppFocusesItsSuccessor() throws {
        let state = makeState(["A", "B", "C"])
        state.focusIndex = 1
        state.remove([state.grid.allApps[1].id])
        #expect(state.currentItems[try #require(state.focusIndex)].title == "C")
    }
}

@MainActor @Suite(.tempDir) struct FolderPageTests {
    @Test func anOpenFolderFollowsItsPageWhenAnInsertionSpillsIt() throws {
        let state = makeState()
        let folder = Folder(name: "F", apps: [installed("A").makeRef()])
        state.replaceGrid(Grid(rows: 1, columns: 2, pages: [
            Page(items: [.app(installed("B").makeRef()), .folder(folder)]),
            Page(items: [.app(installed("C").makeRef())]),
        ]))
        state.openFolder(folder.id)
        // Restoring a temporarily missing app can insert ahead of the open folder.
        state.apply { $0.insert([.app(installed("Returning").makeRef())], page: 0, at: 0) }
        let location = try #require(state.grid.locate(folder.id))
        #expect(location.page == 1)
        #expect(state.currentPage == location.page, "the folder stays over the page containing its icon")
        state.closeFolder(restoringFocus: true)
        let focus = try #require(state.focusIndex)
        #expect(state.currentItems[safe: focus]?.id == folder.id)
    }

    @Test(arguments: [2, 5])
    func resizingKeepsTheFocusedFolderAppVisible(rows: Int) {
        let state = makeState()
        let refs = (1...20).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 3, columns: 2, pages: [Page(items: [.folder(folder)])]))
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 5

        state.resize(rows: rows, columns: 2)
        #expect(state.focusIndex == 5)
        #expect(state.folderPage == 5 / FolderLayout.perPage(state.grid))
        state.undo()
        #expect(state.folderPage == 1)
        state.redo()
        #expect(state.folderPage == 5 / FolderLayout.perPage(state.grid))
    }

    @Test func removingTheLastPagesOnlyAppMovesBackAPage() {
        let state = makeState()
        let refs = (1...29).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.openFolder(folder.id)
        state.folderPage = 1
        state.focusIndex = 28
        state.remove([refs[28].id])
        #expect(state.openFolderID == folder.id)
        #expect(state.folderPage == 0)
        #expect(state.focusIndex == 27)
    }

    @Test func turningAFolderPageKeepsFocusOnTheShownPage() {
        let state = makeState()
        let refs = (1...30).map { installed("App\($0)").makeRef() }
        let folder = Folder(name: "F", apps: refs)
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.folder(folder)])])) // 28 per folder page
        state.openFolder(folder.id)
        state.focusIndex = 1
        state.flipPage(1)
        #expect(state.folderPage == 1)
        #expect(state.focusIndex == 29, "the same slot on page 2")
        state.focusIndex = 28
        state.flipPage(-1)
        #expect(state.focusIndex == 0)
        state.focusIndex = 5
        state.flipPage(1)
        #expect(state.focusIndex == 29, "clamped to the last app when the slot is empty")
    }
}

@MainActor @Suite(.tempDir) struct SaveTests {
    @Test(arguments: [false, true])
    func aFailedBackupRefreshIsReportedWithoutCallingTheLayoutSaveFailed(reportImmediately: Bool) throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        let backup = state.store.backupURL
        // A directory at the backup path makes the final backup rename fail, while the
        // current layout can still be written beside it.
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        var warnings: [(String, String)] = []
        state.onError = { warnings.append(($0, $1)) }
        state.apply { $0.rename(a.id, to: "B") }

        #expect(state.saveNow(reportingFailure: reportImmediately))
        #expect(state.lastSaveError == nil)
        #expect(try state.store.load().allApps.first?.title == "B")
        #expect(!FileManager.default.fileExists(atPath: state.store.dailyBackupURL(day: GridStore.day(of: Date())).path),
                "a directory in place of the backup must not enter daily rotation")
        #expect(warnings.count == (reportImmediately ? 1 : 0))
        state.reportLastBackupFailure() // after a hidden save, or a duplicate notification
        #expect(warnings.count == 1)
        #expect(warnings[0].0.contains("backup"))
        #expect(warnings[0].1.contains("saved"))

        try FileManager.default.removeItem(at: backup)
        state.apply { $0.rename(a.id, to: "C") }
        #expect(state.saveNow())
        #expect(try state.store.loadBackup().allApps.first?.title == "B")
        state.reportLastBackupFailure()
        #expect(warnings.count == 1, "a successful refresh clears the old warning")
    }

    @Test func aBackupFailureOnAQuitBySignalIsOnlyLogged() throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        try FileManager.default.createDirectory(at: state.store.backupURL, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        var warnings = 0
        state.onError = { _, _ in warnings += 1 }
        state.apply { $0.rename(a.id, to: "B") }
        #expect(state.saveNow(reportingFailure: false))
        state.reportLastBackupFailure(forceAlert: true, logOnly: true)
        #expect(warnings == 0)
    }

    @Test func anOlderBackupWarningCannotArriveAfterANewerSuccessfulSave() async throws {
        let state = makeState(["A"])
        #expect(state.saveNow())
        let backup = state.store.backupURL
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "B") }
        var warnings = 0
        state.onError = { _, _ in warnings += 1 }
        var olderDone = false
        state.saveInBackground(reportingFailure: false) { _ in olderDone = true }
        state.writer.queue.async { try? FileManager.default.removeItem(at: backup) }
        // This blocks the main actor until both writes finish. The older write's completion
        // reaches it afterward, even though its backup failed before the newer one succeeded.
        #expect(state.saveNow(reportingFailure: false))
        while !olderDone { try await Task.sleep(for: .milliseconds(10)) }
        state.reportLastBackupFailure()
        #expect(warnings == 0)
        #expect(try state.store.loadBackup().allApps.first?.title == "B")
    }

    func savedTitles(_ state: AppState) throws -> [String] {
        try GridStore.decode(Data(contentsOf: state.store.url)).allApps.map(\.title)
    }

    @Test func changesAreSavedShortlyAfterAndFlushedOnQuit() async throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        #expect(try savedTitles(state) == ["A"], "saves are debounced")
        // Half a second after the change; waits longer on a busy machine rather than fail.
        for _ in 0..<30 where try savedTitles(state) != ["Renamed"] { try await Task.sleep(for: .milliseconds(100)) }
        #expect(try savedTitles(state) == ["Renamed"])

        state.apply { $0.rename(a.id, to: "Again") }
        state.saveNow(reportingFailure: false) // what quitting does
        #expect(try savedTitles(state) == ["Again"])
    }

    @Test func aDelayedSaveIsRecordedAndItsFailureReported() async throws {
        let state = makeState(["A"])
        state.saveNow()
        var errors = 0
        state.onError = { _, _ in errors += 1 }
        let a = try #require(state.grid.allApps.first)
        let folder = state.store.url.deletingLastPathComponent().path
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.saveInBackground() // as the delayed save after a change does: no completion
        for _ in 0..<50 where errors == 0 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(errors == 1)
        #expect(state.lastSaveError != nil)
    }

    @Test func aFailedSaveCoveredByALaterOneOfTheSameGridIsNotReported() async throws {
        let state = makeState(["A"])
        state.saveNow()
        var errors = 0
        state.onError = { _, _ in errors += 1 }
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        let folder = state.store.url.deletingLastPathComponent().path
        let fm = FileManager.default
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        // As hiding does while the delayed save is under way: the same grid queued twice, the
        // first write failing and the second one working.
        var results: [Bool] = []
        state.saveInBackground { results.append($0) }
        state.writer.queue.async { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }
        state.saveInBackground { results.append($0) }
        for _ in 0..<50 where results.count < 2 { try await Task.sleep(for: .milliseconds(100)) }
        #expect(results == [true, true])
        #expect(errors == 0)
        #expect(state.lastSaveError == nil)
        #expect(try savedTitles(state) == ["Renamed"])
    }

    @Test func backgroundSavesLandInOrderWithOnesMadeAtOnce() async throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "One") }
        let first = await withCheckedContinuation { done in state.saveInBackground { done.resume(returning: $0) } }
        #expect(first)
        #expect(try savedTitles(state) == ["One"])

        state.apply { $0.rename(a.id, to: "Two") }
        var finished: Bool?
        state.saveInBackground { finished = $0 }
        state.apply { $0.rename(a.id, to: "Three") }
        #expect(state.saveNow(reportingFailure: false), "quitting waits for the one under way")
        #expect(try savedTitles(state) == ["Three"])
        for _ in 0..<50 where finished == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(finished == true)
        #expect(try savedTitles(state) == ["Three"], "the older save didn't land after it")
        #expect(state.saveNow(), "nothing left to write")
    }

    @Test func anUnchangedGridIsNotSavedAgain() throws {
        let state = makeState(["A"])
        state.saveNow()
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Renamed") }
        state.saveNow()
        state.saveNow() // as each hide and quitting do
        #expect(try savedTitles(state) == ["Renamed"])
        #expect(try state.store.loadBackup().allApps.map(\.title) == ["A"], "still the save before it")

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        reopened.saveNow()
        #expect(try reopened.store.loadBackup().allApps.map(\.title) == ["A"], "nothing changed since loading")
    }

    @Test func exclusionsChosenBeforeTheFirstLayoutAreKept() {
        let url = TempDir.url.appendingPathComponent("grid.json")
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        state.catalogScanned(["A", "B"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B")])
        state.saveNow()

        let reopened = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(!reopened.hasGridFile, "the welcome window still has to make the layout")
        #expect(reopened.grid.removedBundleIDs == ["com.test.B"])
    }

    @Test func anUnreadableLayoutThatCannotBeMovedAsideIsNotSavedOver() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        try Data("not json".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(state.loadProblem?.backup == url)

        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(installed("A").makeRef())])]))
        #expect(!state.saveNow(reportingFailure: false), "not saved, so quitting asks first")
        #expect(state.lastSaveError != nil)
        #expect(try String(contentsOf: url, encoding: .utf8) == "not json")

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try FileManager.default.removeItem(at: url) // the user moved it away
        state.saveNow()
        #expect(try savedTitles(state) == ["A"])
    }

    @Test func recoveryNamesDoNotCollideWithinOneSecond() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("grid.json")
        let original = Data("not json".utf8)
        try original.write(to: url)
        let now = Int(Date().timeIntervalSince1970)
        for second in (now - 2)...(now + 30) {
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("grid.corrupt-\(second).json"),
                                                    withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("grid.partial-\(second).json"),
                                                    withIntermediateDirectories: true)
        }
        let first = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let firstCopy = try #require(first.loadProblem?.backup)
        try original.write(to: url)
        let second = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let secondCopy = try #require(second.loadProblem?.backup)
        #expect(firstCopy != secondCopy)
        #expect(try Data(contentsOf: firstCopy) == original)
        #expect(try Data(contentsOf: secondCopy) == original)

        let partial = Data(#"{"pages":[{"items":[{"type":"app","app":{"name":"No path"}},{"type":"app","app":{"path":"/Applications/A.app"}}]}]}"#.utf8)
        try partial.write(to: url)
        let repaired = AppState(prefs: testPreferences(), store: GridStore(url: url))
        let partialCopy = try #require(repaired.recoveryNotice?.file)
        #expect(repaired.loadProblem == nil)
        #expect(try Data(contentsOf: partialCopy) == partial)
    }
}

@MainActor @Suite(.tempDir) struct UnlistedFolderTests {
    @Test func failedChildMetadataProtectsAppsAndEveryRootAlias() throws {
        let fm = FileManager.default
        let root = TempDir.url.appendingPathComponent("Apps")
        let alias = TempDir.url.appendingPathComponent("Alias")
        let direct = root.appendingPathComponent("Direct.app")
        let nested = root.appendingPathComponent("Locked/Nested.app")
        let target = TempDir.url.appendingPathComponent("Elsewhere/Target.app")
        let linked = root.appendingPathComponent("Linked.app")
        for app in [direct, nested, target] {
            let contents = app.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.\(app.lastPathComponent)"])
                .write(to: contents.appendingPathComponent("Info.plist"))
        }
        try fm.createSymbolicLink(at: linked, withDestinationURL: target)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)

        let result = AppScanner.scanReporting(roots: [alias, root], maxDepth: 3) { url, keys in
            if ["Direct.app", "Locked", "Target.app"].contains(url.lastPathComponent) {
                throw CocoaError(.fileReadNoPermission)
            }
            return try url.resourceValues(forKeys: keys)
        }
        #expect(result.hasReadableRoot)
        #expect(result.apps.isEmpty)
        let protected = [direct.path, nested.path, linked.path,
                         alias.appendingPathComponent("Direct.app").path,
                         alias.appendingPathComponent("Locked/Nested.app").path,
                         alias.appendingPathComponent("Linked.app").path]
        for path in protected {
            #expect(!AppState.isReachable(path, unreachableFolders: result.unlisted))
        }
        var grid = Grid(pages: [Page(items: protected.map {
            .app(AppRef(bundleID: nil, path: $0))
        })])
        _ = Reconciler.reconcile(&grid, installed: [installed("Other")], autoAdd: false,
                                 isReachable: { AppState.isReachable($0, unreachableFolders: result.unlisted) },
                                 pathExists: { _ in false })
        #expect(grid.allApps.map(\.path) == protected)
    }

    @Test func aReadableEmptyScanRemovesGoneAppsButKeepsThoseUnderMissingRoots() throws {
        let root = TempDir.url.appendingPathComponent("Apps")
        let missing = TempDir.url.appendingPathComponent("Missing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let gone = AppRef(bundleID: "com.test.gone", path: root.appendingPathComponent("Gone.app").path)
        let unavailable = AppRef(bundleID: "com.test.unavailable", path: missing.appendingPathComponent("Unavailable.app").path)
        let state = makeState()
        state.replaceGrid(Grid(pages: [Page(items: [.app(gone), .app(unavailable)])]))

        let result = AppScanner.scanReporting(roots: [root, missing])
        #expect(result.apps.isEmpty && result.hasReadableRoot)
        state.catalogScanned(result.apps,
                             outside: AppState.OutsideRead(checked: [gone.path, unavailable.path]),
                             unlisted: result.unlisted,
                             disk: DiskState(missingRoots: [missing.path], mountedVolumes: []),
                             hasReadableRoot: result.hasReadableRoot)
        #expect(state.grid.allApps.map(\.id) == [unavailable.id])

        let failed = AppScanner.scanReporting(roots: [missing])
        #expect(!failed.hasReadableRoot)
        state.catalogScanned(failed.apps, outside: AppState.OutsideRead(checked: [unavailable.path]),
                             unlisted: failed.unlisted,
                             disk: DiskState(missingRoots: [missing.path], mountedVolumes: []),
                             hasReadableRoot: failed.hasReadableRoot)
        #expect(state.grid.allApps.map(\.id) == [unavailable.id])
    }

    @Test(arguments: [false, true], [false, true])
    func unreadableDirectoriesProtectTilesThroughEveryAlias(aliasFirst: Bool, nested: Bool) throws {
        let fm = FileManager.default
        let root = TempDir.url.appendingPathComponent("Real")
        let locked = nested ? root.appendingPathComponent("Locked") : root
        let alias = TempDir.url.appendingPathComponent("Alias")
        try fm.createDirectory(at: locked, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }

        let roots = aliasFirst ? [alias, root] : [root, alias]
        let result = AppScanner.scanReporting(roots: roots)
        let parents = [locked, nested ? alias.appendingPathComponent("Locked") : alias]
        let refs = parents.enumerated().map { i, parent in
            AppRef(bundleID: "com.test.locked\(i)", path: parent.appendingPathComponent("App\(i).app").path)
        }
        for ref in refs {
            #expect(!AppState.isReachable(ref.path, unreachableFolders: result.unlisted))
        }
        // A successful scan elsewhere must not turn the inaccessible apps into removals.
        var grid = Grid(pages: [Page(items: refs.map(GridItem.app))])
        _ = Reconciler.reconcile(&grid, installed: [installed("Other")], autoAdd: false,
                                isReachable: { AppState.isReachable($0, unreachableFolders: result.unlisted) },
                                pathExists: { _ in false })
        #expect(grid.allApps == refs)
        #expect(grid.recentlyPruned.isEmpty)
    }

    @Test func theScannerReportsFoldersItCouldNotList() throws {
        let root = TempDir.url.appendingPathComponent("Apps")
        let locked = root.appendingPathComponent("Locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        let missing = TempDir.url.appendingPathComponent("Missing")

        let result = AppScanner.scanReporting(roots: [root, missing])
        #expect(result.apps.isEmpty)
        // Folders found in a listing are named as the listing names them (/private/var, here).
        #expect(Set(result.unlisted.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path })
            == Set([locked.resolvingSymlinksInPath().path, missing.resolvingSymlinksInPath().path]))
    }

    @Test func aTileNotReadYetIsKeptUntilABackgroundReadFindsItGone() async throws {
        let state = makeState(["A"])
        state.catalogScanned([installed("A")])
        var g = state.grid
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: "/Users/x/Gone/B.app", name: "B")))
        state.replaceGrid(g) // as an undo or a load brings back a tile from outside the scan folders
        #expect(state.grid.allApps.map(\.name) == ["A", "B"], "not read yet: no disk access on the main thread")
        for _ in 0..<50 where state.grid.allApps.count > 1 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.grid.allApps.map(\.name) == ["A"], "read off the main thread, found gone")
    }

    @Test func appsUnderAFolderTheScanCouldNotListAreKept() {
        let state = makeState(["A"])
        var g = state.grid
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: "/Volumes/NAS/Apps/B.app", name: "B")))
        g.pages[0].items.append(.app(AppRef(bundleID: "com.test.C", path: "/Users/x/Denied/C.app", name: "C")))
        state.replaceGrid(g)

        state.catalogScanned([installed("A")], unlisted: ["/Users/x/Denied"])
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "C"], "B's volume isn't mounted; C's folder couldn't be listed")
        state.catalogScanned([installed("A")])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"], "once listed, C's absence counts")
    }
}

@MainActor @Suite(.tempDir) struct OutsideAppTests {
    @Test func loadingAnOlderSpellingOfAKnownAppKeepsItsTile() async throws {
        let state = makeState()
        state.prefs.autoAddApps = false
        let scanned = installed("Zoom.us")
        let old = "/Applications/zoom.us.app"
        let ref = AppRef(bundleID: scanned.bundleID, path: old, name: "zoom.us", displayName: "Meetings")
        // The app is already known before loading the older layout.
        state.catalogScanned([scanned])
        state.catalogScanned([scanned])
        state.outsideReader = { paths in
            AppState.OutsideRead(checked: Set(paths), existing: [old])
        }
        state.replaceGrid(Grid(pages: [Page(items: [.app(ref)])]))
        while !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(10)) }

        #expect(state.grid.allApps.map(\.id) == [ref.id])
        #expect(state.grid.allApps.map(\.path) == [scanned.path])
        #expect(state.grid.allApps.first?.displayName == "Meetings")
        #expect(state.grid.recentlyPruned.isEmpty)
    }

    @Test func aScanChecksAnExcludedAppsOlderSpelling() throws {
        let path = try makeBundle("Zoom.us")
        let old = (path as NSString).deletingLastPathComponent + "/zoom.us.app"
        // Use a real alternate path on either filesystem format.
        if !FileManager.default.fileExists(atPath: old) {
            try FileManager.default.createSymbolicLink(atPath: old, withDestinationPath: path)
        }
        let scanned = InstalledApp(bundleID: "com.test.Zoom.us", path: path, name: "Zoom.us")
        let state = makeState()
        state.prefs.autoAddApps = false
        state.catalogScanned([scanned])
        state.apply { $0.removedBundleIDs.insert(old) }
        state.catalogScanned([scanned])

        #expect(state.grid.removedBundleIDs == [path])
        #expect(state.grid.allApps.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true], [false, true])
    func olderOutsideReadsDoNotReplaceNewerScanResults(deleted: Bool, coveredByScan: Bool) async throws {
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        state.catalogScanned([installed("A")])
        let outside = InstalledApp(bundleID: "com.test.Outside", path: "/Elsewhere/Outside.app", name: "Outside")
        let updated = InstalledApp(bundleID: outside.bundleID, path: outside.path, name: "Updated")
        let latest = AppState.OutsideRead(apps: deleted ? [:] : [outside.path: updated], checked: [outside.path],
                                        existing: deleted ? [] : [outside.path])
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        state.outsideReader = { paths in
            let first = reads.withLock { $0 += 1; return $0 == 1 }
            if !first { return latest }
            release.wait()
            return AppState.OutsideRead(apps: [outside.path: outside], checked: Set(paths), existing: [outside.path])
        }
        var grid = state.grid
        grid.pages[0].items.append(.app(outside.makeRef()))
        state.replaceGrid(grid)
        while reads.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }

        // A newer scan supersedes this read. It may have started before the tile was added,
        // in which case it doesn't cover the outside app and a fresh read is needed.
        state.catalogScanned([installed("A")], outside: coveredByScan ? latest : AppState.OutsideRead())
        release.signal()
        while !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.grid.allApps.map(\.name) == (deleted ? ["A"] : ["A", "Updated"]))
        #expect(state.grid.recentlyPruned.map(\.app.path) == (deleted ? [outside.path] : []))
        #expect(reads.withLock { $0 } == (coveredByScan ? 1 : 2))
    }

    @Test func missingAppsUsesTheCachedExistenceOfAnOutsideCopy() {
        let state = makeState()
        state.prefs.autoAddApps = false
        let original = InstalledApp(bundleID: "com.test.A", path: "/Elsewhere/A.app", name: "A")
        let copy = installed("A")
        state.replaceGrid(Grid(pages: [Page(items: [.app(original.makeRef())])]))
        state.catalogScanned([copy], outside: AppState.OutsideRead(
            apps: [original.path: original], checked: [original.path], existing: [original.path]))

        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.missingApps == [copy], "an existing outside copy does not claim the scanned copy")
    }

    /// A minimal app bundle in the test's folder, outside every scan folder.
    func makeBundle(_ name: String) throws -> String {
        let app = TempDir.url.appendingPathComponent("Elsewhere/\(name).app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": "com.test.\(name)", "CFBundleName": name]
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        return app.path
    }

    @Test func anAppRenamedInOtherCapitalsIsNotReadAsAnotherAppOutsideTheScan() throws {
        // The tile's old spelling still opens the app on a disk that ignores case, so reading it
        // as an app from elsewhere would keep the tile there and add the new spelling beside it.
        let path = try makeBundle("Zoom.us")
        let old = (path as NSString).deletingLastPathComponent + "/zoom.us.app"
        let state = makeState()
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [.app(AppRef(bundleID: "com.test.Zoom.us", path: old, name: "zoom.us"))])]))
        state.catalogScanned([InstalledApp(bundleID: "com.test.Zoom.us", path: path, name: "Zoom.us")])
        #expect(state.grid.allApps.map(\.path) == [path])
    }

    @Test func rebuildingKeepsAppsAddedFromOutsideTheScanFolders() throws {
        let path = try makeBundle("Outside")
        let state = makeState(["A"])
        state.catalogScanned(["A", "B"].map(installed))
        state.addApps([InstalledApp(bundleID: "com.test.Outside", path: path, name: "Outside")])
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "Outside"])

        state.build(style: .alphabetical)
        #expect(state.grid.allApps.map(\.name) == ["A", "B", "Outside"])
        #expect(state.selectableApps.map(\.path).contains(path), "still offered in Choose Apps")
    }
}

@MainActor @Suite(.tempDir) struct WelcomeExclusionTests {
    @Test(arguments: [false, true])
    func removingEveryAppDoesNotRestartSetup(legacy: Bool) throws {
        let state = makeState(["A"])
        if legacy {
            var old = state.grid
            old.hasCreatedLayout = false
            try state.store.save(old)
        }
        let editing = legacy ? AppState(prefs: testPreferences(), store: state.store) : state
        editing.remove(editing.grid.allApps.map(\.id))
        #expect(editing.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(reopened.hasGridFile, "an intentionally empty layout has already completed setup")
        #expect(reopened.grid.allApps.isEmpty)
        reopened.catalogScanned([installed("A"), installed("B")])
        #expect(reopened.grid.allApps.map(\.name) == ["B"], "new apps still reconcile into the existing layout")
    }

    @Test func anExplicitlyEmptyLayoutSurvivesRelaunch() {
        let state = makeState()
        state.apply { $0.setPageTitle(0, "Work") }
        #expect(state.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(reopened.hasGridFile)
        #expect(reopened.grid.pages.first?.title == "Work")
    }

    @Test func savedWelcomeChoicesStillNeedSetup() {
        let state = AppState(prefs: testPreferences(), store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.chooseApps(include: [], exclude: [installed("A")])
        #expect(state.saveNow())

        let reopened = AppState(prefs: testPreferences(), store: state.store)
        #expect(!reopened.hasGridFile)
        #expect(reopened.grid.isExcluded(installed("A")))
    }

    @Test func includingTheLastExcludedAppAgainIsSaved() {
        let url = TempDir.url.appendingPathComponent("grid.json")
        let state = AppState(prefs: testPreferences(), store: GridStore(url: url))
        state.catalogScanned(["A", "B"].map(installed))
        state.chooseApps(include: [], exclude: [installed("B")])
        state.saveNow()
        state.chooseApps(include: [installed("B")], exclude: [])
        state.saveNow()

        let reopened = AppState(prefs: testPreferences(), store: GridStore(url: url))
        #expect(reopened.grid.removedBundleIDs.isEmpty)
    }
}

/// The sandbox's bookmarks, played out of the sandbox: a bookmark is the path it was made
/// for, and resolves to wherever `moves` says that item is now.
@MainActor final class FakeSandbox {
    var moves: [String: String] = [:]
    var gone: Set<String> = []
    var cannotOpenBookmarks: Set<String> = []
    var cannotBookmark: Set<String> = []
    private(set) var closed: [String] = []
    /// Bookmarks resolved and started, by the path each was made for.
    private(set) var opened: [String] = []

    func install() {
        let defaults = UserDefaults(suiteName: TempDir.suiteName(for: TempDir.url))!
        FileAccess.backend = FileAccess.Backend(
            isActive: { true },
            defaults: { defaults },
            bookmark: { [self] url in cannotBookmark.contains(url.path) ? nil : Data(url.path.utf8) },
            open: { [self] data in
                let path = String(decoding: data, as: UTF8.self)
                opened.append(path)
                guard !cannotOpenBookmarks.contains(path) else { return nil }
                let now = moves[path] ?? path
                guard !gone.contains(now) else { return nil }
                return (URL(fileURLWithPath: now), now != path)
            },
            close: { [self] in closed.append($0.path) }
        )
    }

    var saved: [String: Data] {
        FileAccess.backend.defaults().dictionary(forKey: "bookmarks") as? [String: Data] ?? [:]
    }
}

// Serialized: `FileAccess` is one for the whole process.
@MainActor @Suite(.tempDir, .serialized) struct SandboxFileAccessTests {
    let sandbox = FakeSandbox()

    @Test func aFailedImagePickKeepsTheWorkingImage() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = URL(fileURLWithPath: "/Users/x/old.jpg")
        let new = URL(fileURLWithPath: "/Users/x/new.jpg")
        #expect(PickedFileAccess.replaceImage(with: old, prefs: prefs))

        sandbox.cannotBookmark.insert(new.path)
        #expect(!PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == old.path)
        #expect(FileAccess.isGranted(old.path))
        #expect(sandbox.saved[old.path] != nil && sandbox.saved[new.path] == nil)

        sandbox.cannotBookmark.remove(new.path)
        sandbox.gone.insert(new.path)
        #expect(!PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == old.path)
        #expect(FileAccess.isGranted(old.path))
        #expect(sandbox.saved[new.path] == nil, "an unselected pending bookmark is not kept")

        sandbox.gone.remove(new.path)
        #expect(PickedFileAccess.replaceImage(with: new, prefs: prefs))
        #expect(prefs.customImagePath == new.path)
        #expect(!FileAccess.isGranted(old.path) && sandbox.saved[old.path] == nil)
    }

    @Test func picksWithoutABookmarkAreNotAddedButPendingBookmarksCanRetry() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let failedFolder = URL(fileURLWithPath: "/Users/x/NoAccess")
        let pendingFolder = URL(fileURLWithPath: "/Users/x/Pending")
        sandbox.cannotBookmark.insert(failedFolder.path)
        #expect(!PickedFileAccess.addFolder(failedFolder, prefs: prefs))
        #expect(prefs.extraFolders.isEmpty)
        sandbox.gone.insert(pendingFolder.path)
        #expect(PickedFileAccess.addFolder(pendingFolder, prefs: prefs))
        #expect(prefs.extraFolders == [pendingFolder.path])
        #expect(sandbox.saved[pendingFolder.path] != nil)

        let failedApp = InstalledApp(bundleID: "com.test.Failed", path: "/Users/x/Failed.app", name: "Failed")
        let pendingApp = InstalledApp(bundleID: "com.test.Pending", path: "/Users/x/Pending.app", name: "Pending")
        let scannedApp = InstalledApp(bundleID: "com.test.Scanned", path: "/Applications/Scanned.app", name: "Scanned")
        sandbox.cannotBookmark.insert(failedApp.path)
        sandbox.cannotBookmark.insert(scannedApp.path)
        sandbox.gone.insert(pendingApp.path)
        #expect(PickedFileAccess.appsWithLastingAccess([failedApp, pendingApp]) == [pendingApp])
        #expect(PickedFileAccess.appsWithLastingAccess([scannedApp], scannedPaths: [scannedApp.path]) == [scannedApp])
        #expect(sandbox.saved[failedApp.path] == nil && sandbox.saved[pendingApp.path] != nil)
    }

    @Test func failedAppBookmarkReopenKeepsTileAndRetriesAfterAccessReturns() async throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let path = TempDir.url.appendingPathComponent("Elsewhere/B.app").path
        #expect(FileAccess.remember(URL(fileURLWithPath: path)))
        let state = makeState(["A"])
        state.prefs.autoAddApps = false
        var grid = state.grid
        grid.pages[0].items.append(.app(AppRef(bundleID: "com.test.B", path: path, name: "B")))
        state.replaceGrid(grid)

        let missing = AppState.OutsideRead(checked: [path])
        state.catalogScanned([installed("A")], outside: missing, reopened: [:])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        #expect(FileAccess.unresolvedAppPaths.contains(path))
        #expect(sandbox.saved[path] != nil)
        state.catalogScanned([installed("A"), installed("B")], outside: missing, reopened: [:])
        #expect(state.grid.allApps.map(\.path) == [installed("A").path, path],
                "an unresolved tile must not become another copy with the same bundle ID")
        #expect(state.missingApps.contains(installed("B")),
                "the other copy must remain available in Add Missing Apps")

        // A later scan must offer the saved bookmark for another attempt, even though
        // the earlier attempt released its active access.
        var backend = FileAccess.backend
        backend.openOffMain = { data in
            FileAccess.Opened(url: URL(fileURLWithPath: String(decoding: data, as: UTF8.self)), stale: false)
        }
        FileAccess.backend = backend
        #expect(FileAccess.bookmarksInUse?.bookmarks[path] != nil)

        let app = URL(fileURLWithPath: path)
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try NSDictionary(dictionary: ["CFBundleIdentifier": "com.test.B"])
            .write(to: contents.appendingPathComponent("Info.plist"))
        // The scan's disk read preceded the successful bookmark reopen; the app must
        // stay while it is checked again with access restored.
        state.catalogScanned([installed("A"), installed("B")], outside: missing,
                             reopened: [path: FileAccess.Opened(url: app, stale: false)])
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        for _ in 0..<50 where !state.outsideReading.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
        #expect(!FileAccess.unresolvedAppPaths.contains(path))
    }

    @Test func failedBookmarkReopenIsRetriedWithoutABackgroundResolver() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let path = "/Users/x/Downloads/A.app"
        #expect(FileAccess.remember(URL(fileURLWithPath: path)))
        sandbox.gone.insert(path)
        #expect(FileAccess.followVanished([path], prefs: prefs).isEmpty)
        #expect(FileAccess.unresolvedAppPaths.contains(path))

        sandbox.gone.remove(path)
        #expect(FileAccess.followVanished([path], prefs: prefs).isEmpty)
        #expect(FileAccess.isGranted(path))
        #expect(!FileAccess.unresolvedAppPaths.contains(path))
    }

    @Test func anAppPickedByPathIsUsedThroughItsBookmark() {
        // Browse hands over a URL made from a path, whose own access can't be started.
        sandbox.install()
        defer { FileAccess.reset() }
        #expect(FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app")))
        #expect(FileAccess.isGranted("/Users/x/Downloads/A.app"))
        #expect(sandbox.opened == ["/Users/x/Downloads/A.app"], "access through the bookmark, not the plain URL")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Downloads/A.app"])
    }

    @Test func aBookmarkThatCannotBeOpenedIsReportedAndRetried() {
        sandbox.install()
        defer { FileAccess.reset() }
        let path = "/Users/x/Downloads/A.app"
        sandbox.gone.insert(path)
        var warned: [String] = []
        let previous = FileAccess.onBookmarkFailure
        FileAccess.onBookmarkFailure = { warned.append($0.path) }
        defer { FileAccess.onBookmarkFailure = previous }

        #expect(!FileAccess.remember(URL(fileURLWithPath: path)))
        #expect(warned == [path])
        #expect(!FileAccess.isGranted(path))
        #expect(sandbox.saved[path] != nil, "the bookmark can be retried")
        sandbox.gone.remove(path)
        #expect(FileAccess.restore(prefs: testPreferences()).isEmpty)
        #expect(FileAccess.isGranted(path))
    }

    @Test func anItemMovedSinceItWasPickedIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.extraFolders = ["/Users/x/Tools"]
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.reset()
        sandbox.install() // a later launch
        sandbox.moves["/Users/x/Tools"] = "/Users/x/Utilities"
        #expect(FileAccess.restore(prefs: prefs) == ["/Users/x/Tools": "/Users/x/Utilities"])
        #expect(FileAccess.isGranted("/Users/x/Utilities") && !FileAccess.isGranted("/Users/x/Tools"))
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Utilities"], "filed under its new path")
        #expect(prefs.extraFolders == ["/Users/x/Utilities"])
    }

    @Test func aScanFolderFollowedWhileFollowingAnAppIsWatchedAgain() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        // The folder's bookmark didn't open at launch, so it is still pending.
        sandbox.gone.insert("/Users/x/Tools")
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: "/Users/x/Tools"), prefs: prefs))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/A.app"))
        let state = AppState(prefs: prefs, store: GridStore(url: TempDir.url.appendingPathComponent("grid.json")))
        state.replaceGrid(Grid(rows: 5, columns: 7, pages: [Page(items: [
            .app(AppRef(bundleID: "com.test.A", path: "/Users/x/A.app", name: "A"))])]))
        var moved = 0
        state.onScanFoldersMoved = { moved += 1 }

        sandbox.gone.remove("/Users/x/Tools")
        sandbox.moves["/Users/x/Tools"] = "/Users/x/Utilities"
        state.rememberPath("/Users/x/Apps/A.app", of: state.grid.allApps[0].id) // as a launch finding it elsewhere does
        #expect(prefs.extraFolders == ["/Users/x/Utilities"])
        #expect(moved == 1, "the watcher and the scan move with the folder")

        state.rememberPath("/Users/x/Apps2/A.app", of: state.grid.allApps[0].id)
        #expect(moved == 1, "not when no folder moved")
    }

    @Test func anItemInTheTrashIsNotFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.customImagePath = "/Users/x/bg.jpg"
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/bg.jpg"))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves["/Users/x/bg.jpg"] = "/Users/x/.Trash/bg.jpg"
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(prefs.customImagePath == "/Users/x/bg.jpg")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/bg.jpg"])
    }

    @Test(arguments: [false, true])
    func bookmarksMovingIntoEachOthersOldPathsKeepTheirAccess(swapping: Bool) {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let a = "/Users/x/A.app", b = "/Users/x/B.app", c = "/Users/x/C.app"
        for path in [a, b] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.reset()
        sandbox.install() // Both apps moved while LaunchGrid was closed.
        let moves = [a: b, b: swapping ? a : c]
        sandbox.moves = moves

        #expect(FileAccess.restore(prefs: prefs) == moves)
        #expect(Set(sandbox.saved.keys) == Set(moves.values))
        for path in moves.values { #expect(FileAccess.isGranted(path)) }

        // The refreshed bookmarks must also work on the next launch.
        FileAccess.reset()
        sandbox.moves = [:]
        sandbox.install()
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        for path in moves.values { #expect(FileAccess.isGranted(path)) }
    }

    @Test func settingsFollowEachBookmarkMoveOnlyOnce() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let a = "/Users/x/Tools", b = "/Users/x/Utilities"
        prefs.extraFolders = [a, b]
        for path in [a, b] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.reset()
        sandbox.install()
        sandbox.moves = [a: b, b: a]

        #expect(FileAccess.restore(prefs: prefs) == sandbox.moves)
        #expect(prefs.extraFolders == [b, a], "each folder follows its own bookmark once")
    }

    @Test func anItemPickedAgainAtItsNewPlaceKeepsOneBookmark() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/A.app"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Apps/A.app"))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves["/Users/x/A.app"] = "/Users/x/Apps/A.app"
        let closedBefore = sandbox.closed.count
        #expect(FileAccess.restore(prefs: prefs) == ["/Users/x/A.app": "/Users/x/Apps/A.app"])
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app"])
        #expect(sandbox.closed.dropFirst(closedBefore) == ["/Users/x/Apps/A.app"], "one access for it, not two")
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
    }

    @Test func movedItemReplacesAnUnopenableBookmarkAtItsNewPlace() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = "/Users/x/A.app", new = "/Users/x/Apps/A.app"
        FileAccess.remember(URL(fileURLWithPath: old))
        FileAccess.remember(URL(fileURLWithPath: new))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves[old] = new
        sandbox.cannotOpenBookmarks.insert(new)

        #expect(FileAccess.restore(prefs: prefs) == [old: new])
        #expect(FileAccess.isGranted(new), "the moved item's working bookmark still grants access")
        #expect(sandbox.saved.keys.sorted() == [new])

        FileAccess.reset()
        sandbox.cannotOpenBookmarks.remove(new)
        sandbox.moves = [:]
        sandbox.install()
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(FileAccess.isGranted(new), "the replacement bookmark survives relaunch")
    }

    @Test func anAppMovedWhileInUseIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app"))
        sandbox.moves["/Users/x/Downloads/A.app"] = "/Users/x/Apps/A.app"
        #expect(FileAccess.followVanished(["/Users/x/Downloads/A.app", "/Applications/B.app"], prefs: prefs)
            == ["/Users/x/Downloads/A.app": "/Users/x/Apps/A.app"])
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app"])
    }

    @Test func anAppMovedWhileInUseIsFollowedThroughABookmarkAScanResolved() throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/A.app"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Downloads/C.app"))
        // As a scan resolves them off the main thread: A moved; C, resolved too, is still there.
        let reopened = ["/Users/x/Downloads/A.app": FileAccess.Opened(url: URL(fileURLWithPath: "/Users/x/Apps/A.app"), stale: true),
                        "/Users/x/Downloads/C.app": FileAccess.Opened(url: URL(fileURLWithPath: "/Users/x/Downloads/C.app"), stale: false)]
        let opened = sandbox.opened.count
        #expect(FileAccess.followVanished(["/Users/x/Downloads/A.app"], prefs: prefs, reopened: reopened)
            == ["/Users/x/Downloads/A.app": "/Users/x/Apps/A.app"])
        #expect(sandbox.opened.count == opened, "nothing resolved again on the main thread")
        #expect(FileAccess.isGranted("/Users/x/Apps/A.app"))
        #expect(FileAccess.isGranted("/Users/x/Downloads/C.app"), "its own access kept")
        #expect(sandbox.closed.filter { $0 == "/Users/x/Downloads/C.app" }.count == 1, "the second access to it ended")
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Apps/A.app", "/Users/x/Downloads/C.app"])
    }

    @Test func aStaleBookmarkIsRemadeAndAnUnreachableOneKept() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        FileAccess.reset()
        sandbox.install()
        sandbox.gone = ["/Volumes/Ext/Apps"] // unmounted
        #expect(FileAccess.restore(prefs: prefs).isEmpty)
        #expect(!FileAccess.isGranted("/Volumes/Ext/Apps"))
        #expect(sandbox.saved.keys.sorted() == ["/Volumes/Ext/Apps"], "kept for when it mounts")
        sandbox.gone = []
        FileAccess.restore(prefs: prefs)
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps"))
    }

    @Test func aFolderOnADriveThatComesBackUnderAnotherNameIsFollowed() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.extraFolders = ["/Volumes/Ext/Apps"]
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps"))
        // Unplugged: the access lapsed with the volume.
        FileAccess.releaseUnmounted(mounted: ["Macintosh HD"])
        #expect(!FileAccess.isGranted("/Volumes/Ext/Apps"))
        #expect(sandbox.closed == ["/Volumes/Ext/Apps"])
        // Plugged back in, mounted as "Ext 1" since a stale "Ext" was still there.
        sandbox.moves["/Volumes/Ext/Apps"] = "/Volumes/Ext 1/Apps"
        #expect(FileAccess.restore(prefs: prefs) == ["/Volumes/Ext/Apps": "/Volumes/Ext 1/Apps"])
        #expect(FileAccess.isGranted("/Volumes/Ext 1/Apps"))
        #expect(prefs.extraFolders == ["/Volumes/Ext 1/Apps"])
    }

    @Test func accessOnMountedVolumesIsKept() {
        sandbox.install()
        defer { FileAccess.reset() }
        FileAccess.remember(URL(fileURLWithPath: "/Volumes/Ext/Apps"))
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.releaseUnmounted(mounted: ["Ext"])
        #expect(FileAccess.isGranted("/Volumes/Ext/Apps") && FileAccess.isGranted("/Users/x/Tools"))
    }

    @Test func appsNoLongerOnTheGridLoseTheirBookmarksAndAccess() {
        sandbox.install()
        defer { FileAccess.reset() }
        for path in ["/Users/x/A.app", "/Users/x/B.app", "/Users/x/Tools"] { FileAccess.remember(URL(fileURLWithPath: path)) }
        FileAccess.forgetApps(notIn: ["/Users/x/A.app"])
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/A.app", "/Users/x/Tools"])
        #expect(sandbox.closed == ["/Users/x/B.app"])
    }
}

@MainActor @Suite(.tempDir) struct FileAccessTests {
    @Test func aMovedItemsSettingsFollowIt() {
        let prefs = testPreferences()
        prefs.extraFolders = ["/Volumes/A/Apps", "/Users/x/Tools"]
        prefs.customImagePath = "/Users/x/Pictures/bg.jpg"
        FileAccess.migrate(prefs, from: "/Users/x/Tools", to: "/Users/x/Utilities")
        FileAccess.migrate(prefs, from: "/Users/x/Pictures/bg.jpg", to: "/Users/x/Pictures/Old/bg.jpg")
        #expect(prefs.extraFolders == ["/Volumes/A/Apps", "/Users/x/Utilities"])
        #expect(prefs.customImagePath == "/Users/x/Pictures/Old/bg.jpg")

        FileAccess.migrate(prefs, from: "/Volumes/A/Apps", to: "/Users/x/Utilities")
        #expect(prefs.extraFolders == ["/Users/x/Utilities"], "no folder twice")
    }

    @Test func onlyAppsNoLongerInUseLoseTheirBookmarks() {
        let bookmarked = ["/Users/x/Tools", "/Users/x/bg.jpg", "/Users/x/A.app", "/Users/x/B.app"]
        #expect(FileAccess.unusedApps(among: bookmarked, inUse: ["/Users/x/A.app"]) == ["/Users/x/B.app"])
    }

    @Test func appsInTheUndoHistoryAreStillInUse() throws {
        let state = makeState(["A", "B"])
        let b = try #require(state.grid.allApps.last)
        state.remove([b.id])
        #expect(state.appPathsInUse.contains(b.path), "⌘Z can bring it back")
    }

    @Test func movedAppsAreFollowedWithoutAnUndoStep() {
        let state = makeState(["A", "B"])
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        #expect(state.grid.allApps.map(\.path) == ["/Applications/A.app", "/Users/x/Apps/B.app"])
        #expect(!state.canUndo)
    }

    @Test func appsMovedDuringADragAreFollowedAtTheDrop() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500) // 100 × 100 cells
        let start = CGPoint(x: 50, y: 50)
        state.dragChanged(start: start, location: CGPoint(x: 120, y: 60))
        #expect(state.drag.active)
        let before = state.grid
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        #expect(state.grid == before, "not under the drag")

        state.cancelDrag(reopeningFolder: false)
        #expect(state.grid.allApps.map(\.path).contains("/Users/x/Apps/B.app"))
        #expect(!state.canUndo)
    }

    @Test func undoAndRedoDoNotBringBackAPlaceAMovedAppLeft() throws {
        let state = makeState(["A", "B"])
        let b = try #require(state.grid.allApps.last)
        state.apply { $0.rename(b.id, to: "Bee") }
        state.apply { $0.move([b.id], toPage: 0, at: 0) }
        state.undo()
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == ["/Applications/A.app", "/Users/x/Apps/B.app"])
        state.redo()
        state.redo()
        #expect(state.grid.allApps.map(\.path) == ["/Users/x/Apps/B.app", "/Applications/A.app"])

        state.rememberPath("/Volumes/Ext/B.app", of: b.id) // as a launch finding it elsewhere does
        state.undo()
        #expect(state.grid.allApps.last?.path == "/Volumes/Ext/B.app")
        #expect(!state.appPathsInUse.contains("/Users/x/Apps/B.app"), "its old bookmark can go")
    }

    @Test func redoingRemovalAfterACopyMovesKeepsItExcluded() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])
        state.undo()

        let moved = InstalledApp(bundleID: beta.bundleID, path: "/Applications/Dev/Xcode-beta.app", name: beta.name)
        state.followMovedApps([beta.path: moved.path])
        state.catalogScanned([original, moved])
        state.redo()

        #expect(state.grid.allApps.map(\.path) == [original.path], "auto-add must not undo the removal")
        #expect(state.grid.removedBundleIDs == [moved.path])
    }

    @Test func movingAScanFolderKeepsRemovedCopiesExcludedThroughUndoAndRedo() throws {
        let state = makeState()
        let original = installed("Xcode")
        let root = "/Users/x/Tools", destination = "/Users/x/Utilities"
        let beta = InstalledApp(bundleID: original.bundleID, path: root + "/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])

        state.followMovedApps([root: destination])
        let moved = InstalledApp(bundleID: beta.bundleID, path: destination + "/Xcode-beta.app", name: beta.name)
        state.catalogScanned([original, moved])
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])

        state.undo()
        #expect(state.grid.item(tile.id)?.app?.path == moved.path)
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])
    }
}

@Suite struct LauncherTests {
    @Test func onlyKnownExternalCopiesAreFallbacks() {
        let installer = "/Volumes/Xcode Installer/Xcode.app"
        let external = "/Volumes/External Apps/Xcode.app"
        #expect(Launcher.shouldRejectFallback(installer))
        #expect(!Launcher.shouldRejectFallback(external, knownPaths: [external]))
        #expect(Launcher.shouldRejectFallback(installer, knownPaths: [external]))
        #expect(!Launcher.shouldRejectFallback("/Applications/Xcode.app"))
    }

    @Test func translocatedCopiesAreNotFallbacks() throws {
        let temporary = "/private/var/folders/x/T/AppTranslocation/ABC/d/Xcode.app"
        #expect(Launcher.shouldRejectFallback(temporary))
        #expect(!Launcher.shouldRejectFallback("/Applications/Xcode.app"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-translocation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let translocated = dir.appendingPathComponent("AppTranslocation/ABC/d/Xcode.app")
        try FileManager.default.createDirectory(at: translocated, withIntermediateDirectories: true)
        let alias = dir.appendingPathComponent("Xcode.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: translocated)
        #expect(Launcher.shouldRejectFallback(alias.path), "a symlink must not hide a translocated copy")
    }

    @Test func copiesInTheTrashAreNotFallbacks() throws {
        #expect(Launcher.isInTrash("/Users/x/.Trash/Xcode.app"))
        #expect(Launcher.isInTrash("/Volumes/Ext/.Trashes/501/Xcode.app"))
        #expect(!Launcher.isInTrash("/Applications/Xcode.app"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-trash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let app = trash.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let alias = dir.appendingPathComponent("Xcode.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)
        #expect(Launcher.isInTrash(alias.path), "a symlink must not hide a Trash copy")
    }

    @Test func cancellingIsNotAnError() {
        #expect(Launcher.isUserCancel(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        let wrapped = NSError(domain: "com.apple.launchservices", code: 1,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(userCanceledErr))])
        #expect(Launcher.isUserCancel(wrapped))
        #expect(!Launcher.isUserCancel(Launcher.NotFound()))
    }
}

@Suite struct ShortcutConflictTests {
    let cmd = UInt32(cmdKey), opt = UInt32(optionKey), shift = UInt32(shiftKey), ctrl = UInt32(controlKey)

    @Test func keypadKeysAreNamedApartFromTheMainKeys() {
        #expect(KeyCombo.keyName(kVK_ANSI_Keypad1) == "Keypad 1")
        #expect(KeyCombo.keyName(kVK_ANSI_KeypadEnter) == "Keypad ⌤")
        #expect(KeyCombo.describe(keyCode: UInt32(kVK_ANSI_Keypad5), modifiers: opt) == "⌥Keypad 5")
        #expect(KeyCombo.keyName(kVK_F5) == "F5")
    }

    @Test func commonEditingCommandsAreFlagged() {
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_C), modifiers: cmd) == "Copy (in most apps)")
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_V), modifiers: cmd) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_C), modifiers: cmd | ctrl) == nil)
    }

    @Test func optionWithAPrintableKeyBlocksTyping() {
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_E), modifiers: opt) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_2), modifiers: opt | shift) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_Space), modifiers: opt) == nil, "the default shortcut")
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_E), modifiers: opt | ctrl) == nil)
    }
}

@MainActor @Suite(.tempDir) struct HotkeyTests {
    @Test func aRefusedRecordedShortcutGoesBackToThePreviousOne() {
        let state = makeState()
        let prefs = state.prefs
        let previous = (keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
        prefs.hotkeyKeyCode = UInt32(kVK_ANSI_K)
        prefs.hotkeyModifiers = UInt32(cmdKey)
        var tried: [UInt32] = []
        let ok = AppDelegate.registerHotkey(prefs: prefs, state: state, fallback: previous,
                                            register: { code, _ in tried.append(code); return code != UInt32(kVK_ANSI_K) },
                                            activeCombo: nil)
        #expect(!ok)
        #expect(tried == [UInt32(kVK_ANSI_K), previous.keyCode])
        #expect(prefs.hotkeyKeyCode == previous.keyCode && prefs.hotkeyModifiers == previous.modifiers, "the saved one works")
        #expect(state.hotkeyProblem?.contains("kept") == true)
    }

    @Test func withoutAFallbackTheRefusedShortcutStaysAndIsExplained() {
        let state = makeState()
        let prefs = state.prefs
        let code = prefs.hotkeyKeyCode
        let ok = AppDelegate.registerHotkey(prefs: prefs, state: state, fallback: nil,
                                            register: { _, _ in false }, activeCombo: nil)
        #expect(!ok)
        #expect(prefs.hotkeyKeyCode == code)
        #expect(state.hotkeyProblem?.contains("won't open LaunchGrid") == true)
    }

    @Test func anAcceptedShortcutClearsTheProblem() {
        let state = makeState()
        state.hotkeyProblem = "old"
        #expect(AppDelegate.registerHotkey(prefs: state.prefs, state: state, fallback: nil,
                                           register: { _, _ in true }, activeCombo: nil))
        #expect(state.hotkeyProblem == nil)
    }
}

@Suite struct ScratchMarkerTests {
    @Test func aMarkerBelongsToTheProcessStartItRecords() {
        let start = 1_800_000_000.123456
        let marker = AppDelegate.scratchMarkerContents(startedAt: start)
        #expect(AppDelegate.isScratchMarker(marker, startedAt: start))
        #expect(!AppDelegate.isScratchMarker(marker, startedAt: start + 60), "a reused pid's later process")
        #expect(AppDelegate.isScratchMarker("", startedAt: start), "a run that couldn't tell its start")
        #expect(AppDelegate.isScratchMarker(marker, startedAt: nil))
    }

    @Test func theKernelGivesThisProcessAStableStartTime() throws {
        let start = try #require(AppDelegate.processStart(getpid()))
        #expect(abs(start - Date().timeIntervalSince1970) < 24 * 3600)
        #expect(AppDelegate.processStart(getpid()) == start)
    }
}

@MainActor @Suite struct BackgroundTests {
    @Test func aSolidColourIsOpaqueWithReduceTransparency() {
        #expect(BackgroundView.solidOpacity(0.5, reduceTransparency: true) == 1)
        #expect(BackgroundView.solidOpacity(0, reduceTransparency: false) == 1)
        #expect(abs(BackgroundView.solidOpacity(0.5, reduceTransparency: false) - 0.6) < 1e-9)
        #expect(BackgroundView.solidOpacity(0.9, reduceTransparency: false) >= 0.15)
    }

    @Test func theGlassTakesTheBackgroundsMostVividColour() throws {
        // A mostly dark blue picture with a grey band: blue, brightened to show on the glass.
        let side = 32
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.15, blue: 0.45, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side / 3))
        let image = try #require(ctx.makeImage())
        let tint = try #require(BackgroundTint.of(image))
        #expect(tint.blue > 0.8 && tint.blue > tint.red + 0.4 && tint.blue > tint.green + 0.3)

        let grey = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        grey.setFillColor(CGColor(gray: 0.4, alpha: 1))
        grey.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let greyImage = try #require(grey.makeImage())
        #expect(BackgroundTint.of(greyImage) == nil, "a grey picture leaves the glass as it is")

        #expect(BackgroundTint.of(NSColor(srgbRed: 0.12, green: 0.13, blue: 0.19, alpha: 1)) == nil, "the default solid colour is nearly grey")
        let orange = try #require(BackgroundTint.of(NSColor.systemOrange))
        #expect(orange.red > orange.blue + 0.5)
    }
}

@Suite struct BlurScaleTests {
    /// Points per working pixel, for a picture blurred by `radius` on a display `points` wide.
    func workingPixel(radius: Double, points: CGFloat, pixelScale: CGFloat, source: CGSize) -> CGFloat {
        let target = ImageBlurCache.Target(radius: radius, size: CGSize(width: points, height: points * 9 / 16), pixelScale: pixelScale)
        return ImageBlurCache.fill(source: source, target) / ImageBlurCache.workingScale(source: source, target)
    }

    @Test func aLightBlurOnALargeDisplayIsWorkedFineEnough() {
        // A 6K wallpaper on a 5K display.
        let six = CGSize(width: 6144, height: 3456)
        #expect(workingPixel(radius: 1, points: 2560, pixelScale: 2, source: six) <= 0.5 + 1e-9)
        #expect(workingPixel(radius: 3, points: 2560, pixelScale: 2, source: six) <= 1.5 + 1e-9)
        // A heavy blur still works at the reduced size.
        #expect(abs(ImageBlurCache.workingScale(source: six, .init(radius: 30, size: CGSize(width: 2560, height: 1440), pixelScale: 2)) - 1600.0 / 6144) < 1e-9)
    }

    @Test func noBlurIsNeverFinerThanTheScreen() {
        let target = ImageBlurCache.Target(radius: 0, size: CGSize(width: 1512, height: 982), pixelScale: 2)
        #expect(ImageBlurCache.workingScale(source: CGSize(width: 6144, height: 3456), target) <= 1)
        #expect(abs(ImageBlurCache.workingScale(source: CGSize(width: 6144, height: 3456), target) - 982.0 / 3456 * 2) < 1e-9, "filled by its height")
    }
}

@Suite(.tempDir) struct BlurCacheIdentityTests {
    @Test func aPictureChangedAnywhereInPlaceIsANewPicture() throws {
        try FileManager.default.createDirectory(at: TempDir.url, withIntermediateDirectories: true)
        let url = TempDir.url.appendingPathComponent("bg.jpg")
        try Data(repeating: 1, count: 200_000).write(to: url)
        let first = ImageBlurCache.identity(of: url)
        #expect(ImageBlurCache.identity(of: url) == first, "the same file reads the same")

        // Written into the same file, as `cp` does: the same inode and the same size.
        func overwrite(at offset: UInt64) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data([2]))
            try handle.close()
        }
        try overwrite(at: 100_000)
        let second = ImageBlurCache.identity(of: url)
        #expect(second != first, "a change between the first and last 64 KB")
        try overwrite(at: 199_999)
        let third = ImageBlurCache.identity(of: url)
        #expect(third != second, "a change at the end")
        try overwrite(at: 0)
        #expect(ImageBlurCache.identity(of: url) != third, "a change at the start")
    }
}

@MainActor @Suite(.tempDir) struct DragDeferralTests {
    @Test func aDeferredRefreshDoesNotMakeAnExistingCopyLookNew() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/Other A.app", name: "Other A")
        state.catalogScanned([installed("A"), installed("B"), copy])

        state.drag.active = true
        state.reconcile() // e.g. a background read finishes before the next scan
        state.catalogScanned([installed("B"), copy])
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.name) == ["B"], "the missing app must not become its existing copy")
    }

    @Test(arguments: [false, true])
    func repeatedScansDuringADragPreserveARenamedAppsTile(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")

        state.drag.active = true
        state.catalogScanned([renamed, installed("B")])
        state.catalogScanned([renamed, installed("B")])
        #expect(state.grid.allApps.first?.path == a.path)
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")
        state.undo()
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.path == renamed.path)
    }

    @Test func consecutiveMovesDuringADragReachTheFinalPath() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.drag.active = true
        state.followMovedApps([a.path: "/Applications/Middle.app"])
        state.followMovedApps(["/Applications/Middle.app": "/Applications/Final.app"])
        #expect(state.grid.allApps.first?.path == a.path)
        state.cancelDrag()

        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
        state.undo()
        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
        state.redo()
        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
    }

    /// The bookmark of an app that moved mid-drag is filed under its new path at once, while
    /// the grid follows at the drop: a save in between must count the new path as in use.
    @Test func whereAnAppMovedMidDragIsInUseBeforeTheDrop() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.drag.active = true
        state.followMovedApps([a.path: "/Applications/Middle.app"])
        state.followMovedApps(["/Applications/Middle.app": "/Applications/Final.app"])
        #expect(state.appPathsInUse.contains("/Applications/Final.app"))
        #expect(state.pathsInUse.contains("/Applications/Final.app"))
        state.cancelDrag()
        #expect(state.appPathsInUse.contains("/Applications/Final.app"))
        #expect(!state.appPathsInUse.contains("/Applications/Middle.app"))
    }

    @Test func swappingPathsDuringADragUpdatesHistoryOnlyOnce() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        let b = try #require(state.grid.allApps.last)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.drag.active = true
        state.followMovedApps([a.path: b.path, b.path: a.path])
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
    }

    @Test func aScanDuringADragWaitsForTheDrop() {
        let state = makeState(["A"])
        state.catalogScanned([installed("A")])
        state.drag.active = true
        state.catalogScanned(["A", "B"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["A"], "the drag's slots stay as they are")
        state.cancelDrag()
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
    }

    @Test func escapeDuringADragOutOfAFolderReopensIt() throws {
        let state = makeState(["A", "B", "C"])
        let ids = state.grid.pages[0].items.map(\.id)
        state.apply { _ = $0.group(Array(ids.prefix(2)), name: "F") }
        let folder = try #require(state.grid.pages[0].items.compactMap(\.folder).first)
        state.openFolder(folder.id)
        state.drag.active = true
        state.drag.source = .folder(folder.id)
        state.closeFolder() // as dragging out of it does
        state.cancelDrag()
        #expect(state.openFolderID == folder.id)

        state.drag.active = true
        state.drag.source = .folder(folder.id)
        state.closeFolder()
        state.didHide()
        #expect(state.openFolderID == nil, "hiding closes it")
    }

    @Test func aSearchEndedAnotherWayForgetsTheFolderItStartedIn() throws {
        let state = makeState(["A", "B", "C"])
        let ids = state.grid.pages[0].items.map(\.id)
        state.apply { _ = $0.group(Array(ids.prefix(2)), name: "F") }
        let folder = try #require(state.grid.pages[0].items.compactMap(\.folder).first)
        state.openFolder(folder.id)
        state.folderBeforeSearch = (folder.id, 0) // as typing does
        state.openFolderID = nil
        state.query = "c"
        state.didHide()
        state.endSearch()
        #expect(state.openFolderID == nil, "a later ⌘F or Esc doesn't reopen it")

        state.openFolder(folder.id)
        state.folderBeforeSearch = (folder.id, 0)
        state.openFolderID = nil
        state.query = "c"
        state.endSearch()
        #expect(state.openFolderID == folder.id, "ending the search itself still goes back")
    }

    @Test func swipingPastTheFirstOrLastPageGivesWayLittle() {
        let state = makeState(["A"])
        state.apply { _ = $0.addPage() }
        #expect(state.swipeOffset(for: -300, width: 1000) == -300, "towards the next page")
        let pastFirst = state.swipeOffset(for: 300, width: 1000)
        #expect(pastFirst > 0 && pastFirst < 200)
        #expect(state.swipeOffset(for: 3000, width: 1000) < 200, "never past a fifth of the page")
        #expect(state.swipeOffset(for: 900, width: 1000) > pastFirst, "further still gives a little more")
        state.goToPage(1)
        #expect(state.swipeOffset(for: 300, width: 1000) == 300)
        #expect(state.swipeOffset(for: -300, width: 1000) == -pastFirst)
        #expect(state.swipeOffset(for: 900, width: 1000) == 600, "at most 0.6 of a page")
    }
}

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

/// In the serialized sandbox suite: `FileAccess` is shared, and another suite's sandbox would
/// swap its backend while a test here awaits.
extension SandboxFileAccessTests {
    @Test func filesPickedForActionsAreForgottenOnceNoActionUsesThem() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.customImagePath = "/Users/x/bg.jpg"
        for path in ["/Users/x/notes.txt", "/Users/x/old.txt", "/Users/x/Editor.app", "/Users/x/bg.jpg"] {
            #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path)))
        }
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.forgetUnused(notIn: ["/Users/x/notes.txt", "/Users/x/Editor.app"], prefs: prefs)
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Editor.app", "/Users/x/Tools", "/Users/x/bg.jpg", "/Users/x/notes.txt"],
                "a folder setting's and the background picture's bookmarks stay")
        #expect(sandbox.closed == ["/Users/x/old.txt"])
        #expect(FileAccess.url(for: "/Users/x/notes.txt") == URL(fileURLWithPath: "/Users/x/notes.txt"))

        prefs.customImagePath = nil
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Tools", "/Users/x/bg.jpg"],
                "the picture had stopped being an action's: its setting forgets it")
    }

    /// The grid can save while the action editor is open (a rescan, a rename): what it picked
    /// but hasn't saved yet keeps its bookmark until the editor closes.
    @Test func filesPickedInAnOpenEditorKeepTheirBookmarksUntilItCloses() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let file = "/Users/x/notes.txt", app = "/Users/x/Editor.app", picture = "/Users/x/icon.png"
        let state = makeState(["A"])
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        state.actionEditor = model
        for path in [file, app, picture] { #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path))) }
        model.filePath = file
        model.appPath = app
        model.imagePath = picture

        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        for path in [file, app, picture] {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still the editor's")
        }

        // Closed without saving, they go at the next save.
        state.actionEditor = nil
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect([file, app, picture].allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
    }

    @Test func changingSettingsKeepsBookmarksUsedByActions() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let folder = "/Users/x/Tools", picture = "/Users/x/bg.jpg", icon = "/Users/x/icon.png"
        let other = "/Users/x/Unused", newPicture = "/Users/x/new.jpg"
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: folder), prefs: prefs))
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: other), prefs: prefs))
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: icon), prefs: prefs))
        // Picked for actions too: a folder to open, the picture to open and an action's icon.
        for path in [folder, picture, icon] { #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path))) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))
        #expect(FileAccess.isGranted(icon) && sandbox.saved[icon] != nil, "the old background is still an action's icon")

        let state = makeState(["A"])
        let openFolder = Action(name: "Tools", kind: .openFile(path: folder, appPath: nil))
        let openPicture = Action(name: "Picture", icon: .image(path: icon), kind: .openFile(path: picture, appPath: nil))
        state.apply { $0.pages[0].items += [.action(openFolder), .action(openPicture)] }
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)

        // The settings change; the actions still need the same items.
        prefs.extraFolders.removeAll { $0 == folder || $0 == other }
        FileAccess.releaseSetting(folder, prefs: prefs)
        FileAccess.releaseSetting(other, prefs: prefs)
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        for path in [folder, picture, icon] {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still an action's")
            #expect(!sandbox.closed.contains(path))
        }
        #expect(sandbox.saved[other] == nil && sandbox.closed == [other], "no action used it")
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { sandbox.saved[$0] != nil })

        // They come back at the next launch.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect([folder, picture, icon].allSatisfy(FileAccess.isGranted))

        // Removed, the actions can still come back with ⌘Z: the history keeps their access.
        state.remove([openFolder.id, openPicture.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })

        // Once nothing refers to them, they go as usual.
        FileAccess.forgetUnused(notIn: state.appPathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
        #expect(sandbox.saved[newPicture] != nil && FileAccess.isGranted(newPicture), "the background keeps its own")
    }

    @Test func changingSettingsKeepsBookmarksUsedByLoadedActions() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let folder = "/Users/x/Tools", app = "/Users/x/Apps/Viewer.app", other = "/Users/x/Unused"
        let picture = "/Users/x/bg.jpg", newPicture = "/Users/x/new.jpg", notes = "/Users/x/notes.txt"
        // Access comes only from settings: scan folders and the background picture.
        for path in [folder, app, other] { #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: path), prefs: prefs)) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))

        // A loaded layout's actions refer to them, never picked in the action editor: one opens
        // the folder, one opens a file with the app and shows the picture as its icon.
        let state = makeState(["A"])
        let wire = { FileAccess.pathsInUse = { [weak state] in state?.pathsInUse ?? [] } }
        wire()
        let openFolder = Action(name: "Tools", kind: .openFile(path: folder, appPath: nil))
        let openNotes = Action(name: "Notes", icon: .image(path: picture), kind: .openFile(path: notes, appPath: app))
        state.apply { $0.pages[0].items += [.action(openFolder), .action(openNotes)] }
        #expect(sandbox.saved[notes] == nil, "an imported path gets no bookmark")

        // The settings change before anything was saved.
        prefs.extraFolders.removeAll { [folder, app, other].contains($0) }
        for path in [folder, app, other] { FileAccess.releaseSetting(path, prefs: prefs) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        let used = [folder, app, picture]
        for path in used {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still an action's")
            #expect(!sandbox.closed.contains(path))
        }
        #expect(sandbox.saved[other] == nil && sandbox.closed == [other], "no action used it")
        #expect(sandbox.saved[notes] == nil && !FileAccess.isGranted(notes))
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { sandbox.saved[$0] != nil })

        // They come back at the next launch, and stay the actions' until no action uses them.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(used.allSatisfy(FileAccess.isGranted))
        #expect(FileAccess.isGranted(newPicture))
        wire()

        // Removed, undone and redone, the actions can still come back: the history keeps access.
        state.remove([openFolder.id, openNotes.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })
        state.undo()
        #expect(state.grid.allActions.count == 2)
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        state.redo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })

        // Once neither a setting, an action nor the history refers to them, they go.
        FileAccess.forgetUnused(notIn: state.appPathsInUse, prefs: prefs)
        #expect(used.allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
        #expect(used.allSatisfy(sandbox.closed.contains))
        #expect(sandbox.saved[newPicture] != nil && FileAccess.isGranted(newPicture), "the background keeps its own")
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(!used.contains(where: FileAccess.isGranted) && FileAccess.isGranted(newPicture))
    }

    // A folder whose name ends in .app looks like a Browse-added app to save-time cleanup.
    @Test(arguments: ["/Users/x/Tools", "/Users/x/Tools.app"])
    func changingSettingsKeepsFolderBookmarksUsedByLoadedActionDescendants(tools: String) {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let docs = "/Users/x/Docs"
        let notes = "\(tools)/notes.txt", viewer = "\(tools)/Viewer.app", icon = "\(tools)/icon.png"
        // Starts like `docs`, but isn't inside it.
        let sibling = "/Users/x/Docsets/a.txt"
        // Holds the grid's apps, which don't keep it.
        let apps = "/Applications"
        // Access comes only from settings: three scan folders.
        for path in [tools, docs, apps] { #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: path), prefs: prefs)) }

        // A loaded layout's actions use a file, an app and a picture inside `tools`, and a file
        // next to `docs`, none of them picked in the action editor.
        let state = makeState(["A"])
        let wire = {
            FileAccess.pathsInUse = { [weak state] in state?.pathsInUse ?? [] }
            FileAccess.actionPathsInUse = { [weak state] in state?.actionPathsInUse ?? [] }
        }
        wire()
        let openNotes = Action(name: "Notes", icon: .image(path: icon), kind: .openFile(path: notes, appPath: viewer))
        let openSibling = Action(name: "Docset", kind: .openFile(path: sibling, appPath: nil))
        state.apply { $0.pages[0].items += [.action(openNotes), .action(openSibling)] }

        // The settings change: `tools` stays for the actions inside it, `docs` goes.
        #expect(state.appPathsInUse.contains { $0.hasPrefix(apps + "/") })
        prefs.extraFolders.removeAll { [tools, docs, apps].contains($0) }
        for path in [tools, docs, apps] { FileAccess.releaseSetting(path, prefs: prefs) }
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil, "the actions inside it still need it")
        #expect(!sandbox.closed.contains(tools))
        #expect(sandbox.saved[docs] == nil && sandbox.closed.contains(docs), "a similarly named sibling doesn't keep it")
        #expect(sandbox.saved[apps] == nil && sandbox.closed.contains(apps), "the grid's apps inside it don't keep it")
        #expect(sandbox.closed.count == 2)
        for path in [notes, viewer, icon, sibling] {
            #expect(sandbox.saved[path] == nil && !FileAccess.isGranted(path), "\(path) gets no access of its own")
        }
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // It comes back at the next launch.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(FileAccess.isGranted(tools))
        wire()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // Removed, undone and redone, the action can still come back: the history keeps access.
        state.remove([openNotes.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)
        state.undo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        state.redo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // Each of them alone keeps it: the file, the app that opens it, the picture.
        for path in [notes, viewer, icon] {
            FileAccess.forgetUnused(notIn: state.appPathsInUse.union([path]), actionsInUse: [path], prefs: prefs)
            #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil, "\(path) still needs it")
        }

        // Once nothing inside it is referred to, even in the history, it goes.
        FileAccess.forgetUnused(notIn: state.appPathsInUse.union([sibling]), actionsInUse: [sibling], prefs: prefs)
        #expect(!FileAccess.isGranted(tools) && sandbox.saved[tools] == nil && sandbox.closed.contains(tools))
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(!FileAccess.isGranted(tools))
    }

    @Test func aFolderBookmarkCoversOnlyWhatIsInsideIt() {
        #expect(FileAccess.isUsed("/Users/x/Tools", exactly: ["/Users/x/Tools"], inside: []))
        #expect(FileAccess.isUsed("/Users/x/Tools", exactly: [], inside: ["/Users/x/Tools/a/b.txt"]))
        #expect(!FileAccess.isUsed("/Users/x/Tools", exactly: ["/Users/x/Tools/a/b.txt"], inside: []), "only actions keep a folder")
        #expect(!FileAccess.isUsed("/Users/x/Tools", exactly: [], inside: ["/Users/x/ToolsOld/a.txt", "/Users/x"]))
    }

    @Test func aSettingSharedWithALoadedActionOutlivesItAfterASave() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let picture = "/Users/x/bg.jpg", newPicture = "/Users/x/new.jpg"
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))
        // A save reported the picture as an action's icon; the grid is not asked again.
        FileAccess.forgetUnused(notIn: [picture], prefs: prefs)
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        #expect(FileAccess.isGranted(picture) && sandbox.saved[picture] != nil)
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved[picture] == nil && sandbox.closed == [picture])
    }

    @Test func aMovedFilesBookmarkStaysAnActionsAtItsNewPlace() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = "/Users/x/notes.txt", new = "/Users/x/Archive/notes.txt"
        FileAccess.rememberForAction(URL(fileURLWithPath: old))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves[old] = new
        #expect(FileAccess.restore(prefs: prefs) == [old: new])
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved.isEmpty, "still counted as an action's file, so it goes when unused")
    }

    @Test func actionFilesAndTheirAppsAreInUseThroughTheHistory() {
        let state = makeState(["A"])
        let file = Action(name: "Notes", kind: .openFile(path: "/Users/x/notes.txt", appPath: "/Users/x/Editor.app"))
        state.apply { $0.pages[0].items.append(.action(file)) }
        state.remove([file.id])
        #expect(state.pathsInUse.isSuperset(of: ["/Users/x/notes.txt", "/Users/x/Editor.app", "/Applications/A.app"]),
                "⌘Z can bring it back")
        #expect(!state.appPathsInUse.contains("/Users/x/notes.txt"))
    }

    @Test func aPendingBookmarkIsRetriedWhenTheActionRuns() async throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let old = "/Volumes/Ext/notes.txt", new = "/Volumes/Ext/Moved/notes.txt"
        FileAccess.rememberForAction(URL(fileURLWithPath: old))
        FileAccess.reset()
        sandbox.install()
        #expect(FileAccess.hasPendingBookmark(old))
        sandbox.moves[old] = new
        let state = makeState(["A"])
        let opener = FakeOpener()
        opener.install(on: state)
        let file = Action(name: "Notes", kind: .openFile(path: old, appPath: nil))
        state.apply { $0.pages[0].items.append(.action(file)) }
        await state.run(file, argument: nil)?.value
        #expect(opener.opened.map(\.path) == [new], "followed to where it went")
        #expect(state.grid.item(file.id)?.action?.kind == .openFile(path: new, appPath: nil))
        #expect(!FileAccess.hasPendingBookmark(new))
    }
}

@MainActor @Suite(.tempDir) struct ActionEditorTests {
    let gh = Action(name: "Search GitHub", keywords: ["gh"], kind: .openURL(template: "https://github.com/search?q={query}"))

    @Test func theEditorKnowsWhenItHasChangesAndWhichActionItIsFor() {
        let fresh = ActionEditorModel(action: nil, pageID: nil, others: [gh])
        #expect(!fresh.hasChanges && fresh.edits(nil) && !fresh.edits(gh))
        fresh.template = "https://example.com"
        #expect(fresh.hasChanges)
        fresh.template = ""
        #expect(!fresh.hasChanges, "back as it was is no change")

        let existing = ActionEditorModel(action: gh, pageID: nil, others: [gh])
        #expect(!existing.hasChanges, "filling in the action's own fields is no change")
        #expect(existing.edits(gh) && !existing.edits(nil))
        existing.symbol = "bolt"
        existing.iconChoice = .symbol
        #expect(existing.hasChanges)
    }

    @Test func aNewLinkActionGoesToTheChosenPageAsOneUndoStep() throws {
        let state = makeState(["A", "B"])
        state.apply { $0.pages.append(Page(items: [.app(AppRef(bundleID: "c", path: "/Applications/C.app", name: "C"))])) }
        let model = ActionEditorModel(action: nil, pageID: state.grid.pages[1].id, others: state.grid.allActions)
        #expect(!model.save(to: state), "nothing saves without a name and a link")
        #expect(model.errors.count == 2)
        model.name = "Docs"
        model.template = "https://example.com/{query}"
        model.keywordsText = "Docs, d"
        #expect(model.errors.isEmpty && model.save(to: state))
        let saved = try #require(state.grid.pages[1].items.last?.action)
        #expect(saved.name == "Docs" && saved.keywords == ["docs", "d"] && saved.icon == .symbol("link"))
        state.undo()
        #expect(state.grid.allActions.isEmpty)
    }

    @Test func validationNeedsANameAValidLinkAndKeywordsWithoutSpaces() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [gh])
        model.name = "  "
        model.template = "not a link"
        model.keywordsText = "ok, two words"
        #expect(model.errors == ["Enter a name.", "This isn't a valid link. Include its scheme, as in https://",
                                 "Keywords can't contain spaces: “two words”"])
        model.name = "Docs"
        model.template = "https://example.com/?q={query}"
        model.keywordsText = "GH"
        #expect(model.errors.isEmpty)
        #expect(model.warnings == ["“gh” is also a keyword of Search GitHub."], "a repeated keyword warns, not blocks")
        #expect(model.canSave)
        // As search tells keywords apart: case and accents in either action don't hide a repeat.
        let cafe = Action(name: "Café", keywords: ["CAFÉ"], kind: .openURL(template: "https://example.com"))
        let other = ActionEditorModel(action: nil, pageID: nil, others: [cafe])
        other.keywordsText = "cafe, Cafe, café"
        #expect(other.keywords == ["cafe"])
        #expect(other.warnings == ["“cafe” is also a keyword of Café."])
        model.kind = .command
        #expect(model.errors == [Sandbox.isActive || !ActionEditorModel.KindChoice.command.isAvailable
                                 ? ActionRunner.Failure.commandsUnavailable.message : "Enter a command."] && !model.canSave)
        model.kind = .file
        #expect(model.errors == ["Choose a file or folder."])
        model.kind = .shortcut
        #expect(model.errors == ["Enter the name of a Shortcut."])
        model.shortcutName = "Make GIF"
        #expect(model.draft?.kind == .shortcut(name: "Make GIF", input: nil))
    }

    @Test func editingKeepsItsPlaceAndIDAndIsOneUndoStep() throws {
        let state = makeState(["A"])
        state.apply { $0.pages[0].items.append(.action(gh)) }
        let model = ActionEditorModel(action: gh, pageID: nil, others: state.grid.allActions)
        #expect(model.warnings.isEmpty, "its own keywords aren't repeats")
        #expect(model.iconChoice == .automatic && model.kind == .link && model.keywordsText == "gh")
        model.keywordsText = "ghs"
        model.fill("emoji", "🐙")
        #expect(model.save(to: state))
        #expect(state.grid.pages[0].items[1] == .action(Action(id: gh.id, name: gh.name, keywords: ["ghs"], icon: .emoji("🐙"), kind: gh.kind)))
        state.undo()
        #expect(state.grid.pages[0].items[1] == .action(gh))
    }

    @Test func searchOnlyMovesOffThePageAndBackAndAnEditedCommandKeepsItsKind() throws {
        let state = makeState(["A"])
        let shell = Action(name: "Build", kind: .shell(command: "make", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        state.apply { $0.pages[0].items += [.action(gh), .action(shell)] }
        state.setShowsOnGrid(gh.id, false)
        #expect(state.grid.pages[0].items.map(\.title) == ["A", "Build"] && state.grid.hiddenActions.map(\.name) == ["Search GitHub"])
        state.undo()
        #expect(state.grid.hiddenActions.isEmpty && state.grid.pages[0].items.count == 3)
        let model = ActionEditorModel(action: shell, pageID: nil, others: [])
        model.name = "Build All"
        #expect(model.errors.isEmpty && model.save(to: state))
        #expect(state.grid.item(shell.id)?.action?.kind == shell.kind)
    }

    @Test func testRunsTheUnsavedDraftWithItsArgument() async throws {
        let state = makeState(["A"])
        let opener = FakeOpener()
        opener.install(on: state)
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.template = "https://example.com/?q={query}"
        model.testArgument = "a b"
        await model.test(with: state)
        #expect(opener.opened == [URL(string: "https://example.com/?q=a%20b")!])
        #expect(model.testFailed == false && state.grid.allActions.isEmpty)
    }
}

@MainActor @Suite(.tempDir) struct ActionReviewRunTests {
    let link = Action(name: "Docs", kind: .openURL(template: "https://example.com/docs"), needsReview: true)

    @Test func anActionNeedingReviewOpensTheEditorInsteadOfRunning() async throws {
        let opener = FakeOpener()
        let state = makeState(["A"])
        opener.install(on: state)
        state.apply { $0.pages[0].items.append(.action(link)) }
        state.isShown = true
        var edited: [Action?] = []
        state.onEditAction = { action, _ in edited.append(action) }
        var hid = 0
        state.onHideForLaunch = { hid += 1 }

        #expect(state.run(link, argument: nil) == nil)
        state.activate(.action(link))
        #expect(edited.map { $0?.id } == [link.id, link.id] && hid == 0 && opener.opened.isEmpty)

        // Saving it from the editor clears the flag, and then it runs.
        let model = ActionEditorModel(action: try #require(edited.first ?? nil), pageID: nil, others: state.grid.allActions)
        #expect(model.needsReview)
        #expect(model.save(to: state))
        let saved = try #require(state.grid.item(link.id)?.action)
        #expect(!saved.needsReview && saved.kind == link.kind && saved.name == link.name)
        await state.run(saved, argument: nil)?.value
        #expect(opener.opened == [URL(string: "https://example.com/docs")!] && edited.count == 2)
        state.undo()
        #expect(state.grid.item(link.id)?.action?.needsReview == true, "undo brings the review back")
    }

    @Test func aCommandNeedingReviewDoesNotStart() throws {
        let state = makeState(["A"])
        let command = Action(name: "Touch", kind: .shell(command: "touch \(TempDir.url.path)/ran", runMode: .background,
                                                          workingDirectory: nil, timeoutSeconds: nil), needsReview: true)
        state.apply { $0.pages[0].items.append(.action(command)) }
        var edited = 0
        state.onEditAction = { _, _ in edited += 1 }
        #expect(state.run(command, argument: nil) == nil)
        #expect(edited == 1 && state.runningActions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: TempDir.url.appendingPathComponent("ran").path))
    }

    @Test func theAppsOwnLayoutLoadsWithoutReview() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let command = Action(name: "Build", kind: .shell(command: "make", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        try store.save(Grid(rows: 3, columns: 4, pages: [Page(items: [.action(command)])],
                            hiddenActions: [Action(name: "Deep", kind: .openURL(template: "obsidian://x"), showsOnGrid: false)]))
        let state = AppState(prefs: testPreferences(), store: store)
        #expect(state.grid.allActions.count == 2 && state.grid.allActions.allSatisfy { !$0.needsReview })
    }
}
