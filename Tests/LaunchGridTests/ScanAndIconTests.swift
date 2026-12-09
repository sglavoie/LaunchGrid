import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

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
