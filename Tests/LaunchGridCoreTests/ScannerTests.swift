import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

@Suite struct BuilderTests {
    @Test func pagesByCategory() {
        let apps = [
            installed("Xcode", category: "public.app-category.developer-tools"),
            installed("Chess", category: "public.app-category.board-games"),
            installed("Pages", category: "public.app-category.productivity"),
            installed("Weird"),
            installed("Terminal", category: "public.app-category.developer-tools"),
        ]
        let g = GridBuilder.build(from: apps, style: .byCategory, rows: 1, columns: 1)
        #expect(g.pages.map(\.title) == ["Developer Tools", "Developer Tools", "Games", "Productivity", "Other"])
        #expect(g.pages.map(titles) == [["Terminal"], ["Xcode"], ["Chess"], ["Pages"], ["Weird"]])
    }

    @Test func alphabetical() {
        let g = GridBuilder.build(from: [installed("b"), installed("A"), installed("c")], style: .alphabetical, rows: 1, columns: 2)
        #expect(g.pages.map(titles) == [["A", "b"], ["c"]])
    }
}

/// Writes a minimal app bundle (just an Info.plist) at `rel` under `root`.
func makeFakeApp(_ rel: String, id: String, in root: URL) throws {
    let fm = FileManager.default
    let contents = root.appendingPathComponent(rel).appendingPathComponent("Contents")
    try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
    let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "x"]
    try (plist as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
}

func tempDir(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
}

@Suite struct ScannerTests {
    @Test func findsAppsInNestedFoldersButNotInsideBundles() throws {
        let fm = FileManager.default
        let root = tempDir("scan")
        func makeApp(_ rel: String, id: String) throws {
            let contents = root.appendingPathComponent(rel).appendingPathComponent("Contents")
            try fm.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "x"]
            try (plist as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try makeApp("One.app", id: "t.one")
        try makeApp("Suite/Two.app", id: "t.two")
        try makeApp("One.app/Contents/Helpers/Helper.app", id: "t.helper")
        try makeApp("Copy/One.app", id: "t.one")
        try fm.createSymbolicLink(at: root.appendingPathComponent("Suite/loop"), withDestinationURL: root)
        defer { try? fm.removeItem(at: root) }

        let found = AppScanner.scan(roots: [root])
        #expect(Set(found.compactMap(\.bundleID)) == ["t.one", "t.two"])
        #expect(found.first { $0.bundleID == "t.two" }?.name == "Two")
    }

    @Test(arguments: ["app", "APP", "App"])
    func findsAppsWhoseExtensionIsInCapitals(ext: String) throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("Shouting.\(ext)", id: "t.shout", in: root)
        try makeFakeApp("Plain.app.app", id: "t.plain", in: root)
        let found = AppScanner.scan(roots: [root])
        #expect(Set(found.compactMap(\.bundleID)) == ["t.shout", "t.plain"])
        #expect(found.first { $0.bundleID == "t.shout" }?.name == "Shouting")
        #expect(found.first { $0.bundleID == "t.plain" }?.name == "Plain.app")
        #expect(AppRef(bundleID: nil, path: root.appendingPathComponent("Shouting.\(ext)").path).name == "Shouting")
    }

    @Test func respectsTheDepthLimitButWalksNestedRootsFully() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("One.app", id: "t.one", in: root)
        try makeFakeApp("a/b/Three.app", id: "t.three", in: root)
        try makeFakeApp("a/b/c/Four.app", id: "t.four", in: root)
        try makeFakeApp("a/b/c/d/Five.app", id: "t.five", in: root)

        #expect(AppScanner.scan(roots: [root]).map(\.name) == ["One", "Three"])
        // An extra root inside a default root's depth limit is walked from its own depth.
        let nested = root.appendingPathComponent("a/b")
        let found = AppScanner.scan(roots: [root, nested]).map(\.name)
        #expect(found == ["One", "Three", "Four", "Five"])
    }

    @Test func keepsCopiesSharingABundleID() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: root)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: root)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Link.app"),
                                                   withDestinationURL: root.appendingPathComponent("Xcode.app"))
        let found = AppScanner.scan(roots: [root])
        #expect(found.map(\.name).sorted() == ["Link", "Xcode-beta"] || found.map(\.name).sorted() == ["Xcode", "Xcode-beta"])
        #expect(found.count == 2, "a symlink to a scanned bundle is the same app")
    }

    @Test func findsHiddenAppLinksButSkipsHiddenFolders() throws {
        let fm = FileManager.default
        let root = tempDir("scan")
        let elsewhere = tempDir("scan-target")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: elsewhere) }
        try makeFakeApp("Safari.app", id: "t.safari", in: elsewhere)
        try makeFakeApp("Secret/Inner.app", id: "t.inner", in: root)
        try makeFakeApp(".Dot.app", id: "t.dot", in: root)
        let link = root.appendingPathComponent("Safari.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: elsewhere.appendingPathComponent("Safari.app"))
        // Like /Applications/Safari.app: a symlink carrying the hidden flag itself.
        #expect(lchflags(link.path, UInt32(UF_HIDDEN)) == 0)
        #expect(chflags(root.appendingPathComponent("Secret").path, UInt32(UF_HIDDEN)) == 0)
        #expect(AppScanner.scan(roots: [root]).map(\.bundleID) == ["t.safari"])
    }

    @Test func reportsTheRealPathOfAnAppFoundThroughASymlink() throws {
        let fm = FileManager.default
        let root = tempDir("scan")
        let elsewhere = tempDir("scan-target")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: elsewhere) }
        try makeFakeApp("Safari.app", id: "t.safari", in: elsewhere)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("Safari.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: elsewhere.appendingPathComponent("Safari.app"))
        let result = AppScanner.scanReporting(roots: [root])
        let real = elsewhere.appendingPathComponent("Safari.app").resolvingSymlinksInPath().path
        #expect(result.apps.count == 1)
        #expect(result.aliases[real] == result.apps.first?.path)
    }

    @Test(arguments: [false, true])
    func alternateAppLinksDoNotCreateDuplicateTiles(realRootFirst: Bool) throws {
        let fm = FileManager.default
        let root = tempDir("scan")
        let elsewhere = tempDir("scan-target")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: elsewhere) }
        try makeFakeApp("Real.app", id: "t.linked", in: elsewhere)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let real = elsewhere.appendingPathComponent("Real.app")
        let first = root.appendingPathComponent("First.app")
        let second = root.appendingPathComponent("Second.app")
        for link in [first, second] {
            try fm.createSymbolicLink(at: link, withDestinationURL: real)
        }
        let result = AppScanner.scanReporting(roots: realRootFirst ? [elsewhere, root] : [root, elsewhere])
        let scanned = try #require(result.apps.first)
        #expect(result.apps.count == 1)
        #expect(result.aliases[second.path] == scanned.path)

        let ref = AppRef(bundleID: scanned.bundleID, path: second.path, displayName: "My App")
        var grid = Grid(pages: [Page(items: [.app(ref)])])
        _ = Reconciler.reconcile(&grid, installed: result.apps, autoAdd: true, aliases: result.aliases)
        #expect(grid.allApps.map(\.path) == [scanned.path])
        #expect(grid.allApps.first?.id == ref.id)
        #expect(grid.allApps.first?.title == "My App")

        var picked = Grid(pages: [Page(items: [.app(scanned.makeRef())])])
        Reconciler.add([try #require(AppScanner.read(appAt: second))], to: &picked,
                       installed: result.apps, aliases: result.aliases)
        #expect(picked.allApps.count == 1)
    }

    @Test(arguments: [false, true], [0, 1, 2])
    func alternateDirectoryLinksDoNotCreateDuplicateTiles(realRootFirst: Bool, linkKind: Int) throws {
        let fm = FileManager.default
        let root = tempDir("scan-directory-links")
        defer { try? fm.removeItem(at: root) }
        try makeFakeApp("Real/Nested/App.app", id: "t.linked", in: root)
        let real = root.appendingPathComponent("Real")
        if linkKind == 1 {
            let bundle = real.appendingPathComponent("Nested/App.app")
            let target = root.appendingPathComponent("Elsewhere.app")
            try fm.moveItem(at: bundle, to: target)
            try fm.createSymbolicLink(at: bundle, withDestinationURL: target)
        } else if linkKind == 2 {
            let nested = real.appendingPathComponent("Nested")
            let target = root.appendingPathComponent("Elsewhere")
            try fm.moveItem(at: nested, to: target)
            try fm.createSymbolicLink(at: nested, withDestinationURL: target)
        }
        let first = root.appendingPathComponent("First")
        let second = root.appendingPathComponent("Second")
        for link in [first, second] {
            try fm.createSymbolicLink(at: link, withDestinationURL: real)
        }
        let result = AppScanner.scanReporting(roots: realRootFirst ? [real, first, second] : [first, second, real])
        let scanned = try #require(result.apps.first)
        #expect(result.apps.count == 1)
        let alternate = second.appendingPathComponent("Nested/App.app")
        #expect(result.aliases[alternate.path] == scanned.path)
        let canonical = real.appendingPathComponent("Nested").resolvingSymlinksInPath().appendingPathComponent("App.app").path
        #expect(canonical == scanned.path || result.aliases[canonical] == scanned.path)

        let ref = AppRef(bundleID: scanned.bundleID, path: alternate.path, displayName: "My App")
        var grid = Grid(pages: [Page(items: [.app(ref)])])
        _ = Reconciler.reconcile(&grid, installed: result.apps, autoAdd: true, aliases: result.aliases)
        #expect(grid.allApps.map(\.path) == [scanned.path])
        #expect(grid.allApps.first?.id == ref.id)
        #expect(grid.allApps.first?.title == "My App")

        var picked = Grid(pages: [Page(items: [.app(scanned.makeRef())])])
        Reconciler.add([try #require(AppScanner.read(appAt: alternate))], to: &picked,
                       installed: result.apps, aliases: result.aliases)
        #expect(picked.allApps.count == 1)

        var excluded = Grid(removedBundleIDs: [alternate.path])
        _ = Reconciler.reconcile(&excluded, installed: result.apps, autoAdd: true, aliases: result.aliases)
        #expect(excluded.allApps.isEmpty, "an excluded app stays excluded through nested links")
    }

    @Test func directoryAliasCyclesStillRecognizeAppsWithoutRepeatingForever() throws {
        let fm = FileManager.default
        let root = tempDir("scan-directory-cycle")
        defer { try? fm.removeItem(at: root) }
        try makeFakeApp("Real/App.app", id: "t.cycle", in: root)
        let real = root.appendingPathComponent("Real")
        let alias = root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        try fm.createSymbolicLink(at: real.appendingPathComponent("Back"), withDestinationURL: root)
        let result = AppScanner.scanReporting(roots: [root], maxDepth: 20)
        let scanned = try #require(result.apps.first)
        #expect(result.apps.count == 1)
        let alternate = real.appendingPathComponent("App.app").path
        #expect(alternate == scanned.path || result.aliases[alternate] == scanned.path)
        #expect(result.aliases.count < 30, "cycles must not generate unbounded path spellings")
    }

    @Test func skipsAppsHiddenByDefaultButReadsThemByHand() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("Shown.app", id: "t.shown", in: root)
        try makeFakeApp("Hidden.app", id: "t.hidden", in: root)
        let hidden = root.appendingPathComponent("Hidden.app")
        let plist: [String: Any] = ["CFBundleIdentifier": "t.hidden", "CFBundlePackageType": "APPL", "LSDefaultSystemHidden": true]
        try (plist as NSDictionary).write(to: hidden.appendingPathComponent("Contents/Info.plist"))
        #expect(AppScanner.scan(roots: [root]).map(\.bundleID) == ["t.shown"])
        #expect(AppScanner.read(appAt: hidden)?.bundleID == "t.hidden")
    }

    @Test func readIsNilWithoutAnInfoPlist() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        let empty = root.appendingPathComponent("Empty.app")
        try FileManager.default.createDirectory(at: empty.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        #expect(AppScanner.read(appAt: empty) == nil)
        #expect(AppScanner.read(appAt: root.appendingPathComponent("Missing.app")) == nil)
        try makeFakeApp("Real.app", id: "t.real", in: root)
        #expect(AppScanner.read(appAt: root.appendingPathComponent("Real.app"))?.bundleID == "t.real")
    }

    @Test func blankBundleIDsCountAsMissing() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("Blank.app", id: "t.blank", in: root)
        let url = root.appendingPathComponent("Blank.app")
        let plist: [String: Any] = ["CFBundleIdentifier": " ", "CFBundlePackageType": "APPL"]
        try (plist as NSDictionary).write(to: url.appendingPathComponent("Contents/Info.plist"))
        let app = try #require(AppScanner.read(appAt: url))
        #expect(app.bundleID == nil)
        #expect(app.key == app.path)
        // A layout saved with an empty ID loads keyed by path as well.
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","bundleID":"","path":"/Applications/X.app"}"#
        let ref = try JSONDecoder().decode(AppRef.self, from: Data(json.utf8))
        #expect(ref.bundleID == nil)
        #expect(ref.key == "/Applications/X.app")
    }

    @Test func readSeesAnUpdatedInfoPlist() throws {
        let root = tempDir("scan")
        defer { try? FileManager.default.removeItem(at: root) }
        try makeFakeApp("App.app", id: "t.old", in: root)
        let url = root.appendingPathComponent("App.app")
        #expect(AppScanner.read(appAt: url)?.bundleID == "t.old")
        // An update rewrites the bundle in place; Bundle(url:) would keep the first answer.
        let plist: [String: Any] = ["CFBundleIdentifier": "t.new", "CFBundlePackageType": "APPL",
                                    "LSApplicationCategoryType": "public.app-category.utilities"]
        try (plist as NSDictionary).write(to: url.appendingPathComponent("Contents/Info.plist"))
        let again = AppScanner.read(appAt: url)
        #expect(again?.bundleID == "t.new")
        #expect(again?.category == "public.app-category.utilities")
    }

    @Test func findsHomebrewFormulaAppsThroughTheFormulasOwnLinks() throws {
        let fm = FileManager.default
        let prefix = tempDir("brew")
        defer { try? fm.removeItem(at: prefix) }
        try makeFakeApp("Cellar/python@3.15/3.15.0/IDLE 3.app", id: "org.python.IDLE", in: prefix)
        try makeFakeApp("Cellar/python@3.14/3.14.8/IDLE 3.app", id: "org.python.IDLE", in: prefix)
        try makeFakeApp("Cellar/qt/6.9/libexec/Designer.app", id: "org.qt.designer", in: prefix)
        try fm.createDirectory(at: prefix.appendingPathComponent("Cellar/ripgrep/15.0/bin"), withIntermediateDirectories: true)
        let opt = prefix.appendingPathComponent("opt")
        try fm.createDirectory(at: opt, withIntermediateDirectories: true)
        for (name, keg) in [("python", "python@3.15/3.15.0"), ("python3", "python@3.15/3.15.0"),
                            ("python@3.14", "python@3.14/3.14.8"), ("python@3.15", "python@3.15/3.15.0"),
                            ("ripgrep", "ripgrep/15.0"), ("qt", "qt/6.9")] {
            try fm.createSymbolicLink(atPath: opt.appendingPathComponent(name).path, withDestinationPath: "../Cellar/\(keg)")
        }
        // Listed through the formulas' own links, not the aliases nor the versioned kegs; only
        // the top of a keg is looked at.
        let paths = AppScanner.scan(roots: [opt]).map { $0.path.split(separator: "/").suffix(3).joined(separator: "/") }
        #expect(paths == ["opt/python@3.14/IDLE 3.app", "opt/python@3.15/IDLE 3.app"])
        #expect(AppScanner.isHomebrewOpt(opt))
        #expect(!AppScanner.isHomebrewOpt(prefix.appendingPathComponent("Cellar")))
    }

    @Test func homebrewAliasesDoNotCreateDuplicateTiles() throws {
        let fm = FileManager.default
        let prefix = tempDir("brew-alias")
        defer { try? fm.removeItem(at: prefix) }
        try makeFakeApp("Cellar/python@3.15/3.15.0/IDLE.app", id: "org.python.IDLE", in: prefix)
        let opt = prefix.appendingPathComponent("opt")
        try fm.createDirectory(at: opt, withIntermediateDirectories: true)
        for name in ["python3", "python@3.15"] {
            try fm.createSymbolicLink(atPath: opt.appendingPathComponent(name).path,
                                      withDestinationPath: "../Cellar/python@3.15/3.15.0")
        }
        let result = AppScanner.scanReporting(roots: [opt])
        let scanned = try #require(result.apps.first)
        let alias = opt.appendingPathComponent("python3/IDLE.app")
        #expect(result.aliases[alias.path] == scanned.path)

        let ref = AppRef(bundleID: scanned.bundleID, path: alias.path, displayName: "My IDLE")
        var grid = Grid(pages: [Page(items: [.app(ref)])])
        _ = Reconciler.reconcile(&grid, installed: result.apps, autoAdd: true, aliases: result.aliases)
        #expect(grid.allApps.map(\.path) == [scanned.path])
        #expect(grid.allApps.first?.id == ref.id)
        #expect(grid.allApps.first?.title == "My IDLE")

        Reconciler.add([try #require(AppScanner.read(appAt: alias))], to: &grid,
                       installed: result.apps, aliases: result.aliases)
        #expect(grid.allApps.count == 1)
    }

    @Test(arguments: [false, true])
    func extraRootCanScanDeeperThanHomebrewOpt(extraRootFirst: Bool) throws {
        let fm = FileManager.default
        let prefix = tempDir("brew-depth")
        defer { try? fm.removeItem(at: prefix) }
        try makeFakeApp("Cellar/qt/6.9/libexec/Designer.app", id: "org.qt.designer", in: prefix)
        let opt = prefix.appendingPathComponent("opt")
        try fm.createDirectory(at: opt, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: opt.appendingPathComponent("qt").path,
                                  withDestinationPath: "../Cellar/qt/6.9")
        let extra = prefix.appendingPathComponent("Extra")
        try fm.createSymbolicLink(at: extra, withDestinationURL: opt)
        #expect(AppScanner.scan(roots: [opt]).isEmpty, "the automatic Homebrew scan stays shallow")
        let result = AppScanner.scan(roots: extraRootFirst ? [extra, opt] : [opt, extra])
        #expect(result.map(\.bundleID) == ["org.qt.designer"], "the explicit root has the full depth budget")
    }

    @Test func anAppReachedThroughSymlinksIsFoundOnce() throws {
        let fm = FileManager.default
        let root = tempDir("scan")
        defer { try? fm.removeItem(at: root) }
        try makeFakeApp("Real/X.app", id: "t.x", in: root)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Alias"), withDestinationURL: root.appendingPathComponent("Real"))
        try fm.createSymbolicLink(at: root.appendingPathComponent("XLink.app"),
                                  withDestinationURL: root.appendingPathComponent("Real/X.app"))
        #expect(AppScanner.scan(roots: [root]).count == 1)
    }
}
