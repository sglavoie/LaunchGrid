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
