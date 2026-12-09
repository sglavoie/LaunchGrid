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
