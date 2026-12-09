import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

@Suite struct ImporterTests {
}

extension ImporterTests {
    @Test func aRootWithDirectAppsDoesNotHideTheLayoutRoot() {
        typealias Row = LaunchpadImporter.Row
        let items = [
            Row(id: 1, type: 1, parent: 0, ordering: 0),
            Row(id: 2, type: 1, parent: 0, ordering: 1),
            Row(id: 10, type: 4, parent: 1, ordering: 0),
            Row(id: 11, type: 4, parent: 1, ordering: 1),
            Row(id: 20, type: 3, parent: 2, ordering: 0),
            Row(id: 21, type: 4, parent: 20, ordering: 0),
        ]
        let apps = [
            10: LaunchpadImporter.AppRow(title: "Unplaced A", bundleID: "test.a"),
            11: LaunchpadImporter.AppRow(title: "Unplaced B", bundleID: "test.b"),
            21: LaunchpadImporter.AppRow(title: "On Page", bundleID: "test.page"),
        ]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [20: "Work"],
                                             rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(result.grid.pages.map(\.title) == ["Work"])
        #expect(result.grid.allApps.map(\.name) == ["On Page"])
        #expect(result.imported == 1)
    }

    @Test func importsAppsDirectlyUnderAParentlessPage() {
        typealias Row = LaunchpadImporter.Row
        let items = [
            Row(id: 1, type: 3, parent: 0, ordering: 0),
            Row(id: 2, type: 4, parent: 1, ordering: 0),
            Row(id: 3, type: 4, parent: 1, ordering: 1),
        ]
        let apps = [
            2: LaunchpadImporter.AppRow(title: "Mail", bundleID: "com.apple.mail"),
            3: LaunchpadImporter.AppRow(title: "Notes", bundleID: "com.apple.Notes"),
        ]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [1: "Work"],
                                             rows: 1, columns: 1) { "/Applications/\($0).app" }
        #expect(result.grid.pages.map(\.title) == ["Work", "Work"])
        #expect(result.grid.allApps.map(\.name) == ["Mail", "Notes"])
        #expect(result.imported == 2)
    }

    /// Apple's database keeps an empty holding page beside the real pages under the layout
    /// root. It isn't imported, so the grid doesn't open on a blank page; a titled empty page is.
    @Test func anEmptyUntitledPageIsNotImported() {
        typealias Row = LaunchpadImporter.Row
        let items = [
            Row(id: 1, type: 1, parent: 0, ordering: 0),
            Row(id: 2, type: 3, parent: 1, ordering: 0),
            Row(id: 3, type: 1, parent: 0, ordering: 1),
            Row(id: 4, type: 3, parent: 3, ordering: 0),
            Row(id: 7, type: 3, parent: 1, ordering: 1),
            Row(id: 8, type: 4, parent: 7, ordering: 0),
            Row(id: 9, type: 3, parent: 1, ordering: 2),
            Row(id: 10, type: 3, parent: 1, ordering: 3),
            Row(id: 11, type: 4, parent: 10, ordering: 0),
        ]
        let apps = [
            8: LaunchpadImporter.AppRow(title: "Mail", bundleID: "com.apple.mail"),
            11: LaunchpadImporter.AppRow(title: "Notes", bundleID: "com.apple.Notes"),
        ]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [9: "Later"],
                                             rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(result.grid.pages.map { $0.items.map(\.title) } == [["Mail"], [], ["Notes"]])
        #expect(result.grid.pages.map(\.title) == [nil, "Later", nil])
    }

    /// A damaged database can list an app entry with no app record: it is counted, so the
    /// summary can say something was left out, though it has no title to name.
    @Test func appEntriesWithoutARecordAreCountedAsUnreadable() {
        typealias Row = LaunchpadImporter.Row
        let items = [
            Row(id: 1, type: 3, parent: 0, ordering: 0),
            Row(id: 2, type: 4, parent: 1, ordering: 0),
            Row(id: 3, type: 4, parent: 1, ordering: 1),
            Row(id: 4, type: 2, parent: 1, ordering: 2),
            Row(id: 5, type: 4, parent: 4, ordering: 0),
        ]
        let apps = [2: LaunchpadImporter.AppRow(title: "Mail", bundleID: "com.apple.mail")]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:],
                                             rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(result.grid.allApps.map(\.name) == ["Mail"])
        #expect(result.imported == 1 && result.skipped.isEmpty)
        #expect(result.unreadable == 2)
    }

    /// A blank bundle ID is no bundle ID: it isn't looked up, and a tile found by path gets
    /// the app's own ID rather than the blank one.
    @Test func aBlankBundleIDIsNotUsed() throws {
        typealias Row = LaunchpadImporter.Row
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lp-blank-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Tool.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        let info: NSDictionary = ["CFBundleIdentifier": "test.tool", "CFBundlePackageType": "APPL"]
        info.write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        let items = [
            Row(id: 1, type: 3, parent: 0, ordering: 0),
            Row(id: 2, type: 4, parent: 1, ordering: 0),
            Row(id: 3, type: 4, parent: 1, ordering: 1),
        ]
        let apps = [
            2: LaunchpadImporter.AppRow(title: "Tool", bundleID: "  ", customPath: app.path),
            3: LaunchpadImporter.AppRow(title: "Blank", bundleID: " "),
        ]
        var looked: [String] = []
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:],
                                             rows: 5, columns: 7) { looked.append($0); return "/Applications/\($0).app" }
        #expect(looked.isEmpty)
        #expect(result.grid.allApps.map(\.bundleID) == ["test.tool"])
        #expect(result.skipped == ["Blank"])
    }

    /// Builds a Launchpad-style DB: root(1) → pages → apps and a folder (type 2) with its own page.
    func makeFixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lp-\(UUID().uuidString).db")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, storeid VARCHAR, category_id INTEGER, moddate REAL, bookmark BLOB);
        CREATE TABLE groups (item_id INTEGER PRIMARY KEY, category_id INTEGER, title VARCHAR);
        INSERT INTO items VALUES (1,'',0,1,0,0), (2,'',0,1,0,0), (3,'',0,1,0,0);
        INSERT INTO items VALUES (10,'',0,3,1,0);          -- holding page on root 1
        INSERT INTO items VALUES (20,'',0,3,2,1), (21,'',0,3,2,0);  -- pages, out of order
        INSERT INTO items VALUES (100,'',0,4,20,0), (101,'',0,4,21,1), (102,'',0,2,21,0), (103,'',0,3,102,0);
        INSERT INTO items VALUES (104,'',0,4,103,0), (105,'',0,4,103,1), (106,'',0,4,21,2), (107,'',0,6,21,3);
        INSERT INTO apps VALUES (100,'Safari','com.apple.Safari',NULL,NULL,0,NULL);
        INSERT INTO apps VALUES (101,'Mail','com.apple.mail',NULL,NULL,0,NULL);
        INSERT INTO apps VALUES (104,'Notes','com.apple.Notes',NULL,NULL,0,NULL);
        INSERT INTO apps VALUES (105,'Gone','com.gone',NULL,NULL,0,NULL);
        INSERT INTO apps VALUES (106,'Mail again','com.apple.mail',NULL,NULL,0,NULL);
        INSERT INTO groups VALUES (102,NULL,'Stuff');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        return url
    }

    @Test func importsPagesFoldersAndSkipsUnresolvable() throws {
        let url = try makeFixture()
        defer { try? FileManager.default.removeItem(at: url) }
        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { id in
            id == "com.gone" ? nil : "/Applications/\(id).app"
        }
        #expect(r.grid.pages.count == 2)
        #expect(titles(r.grid.pages[0]) == ["Stuff", "Mail"])
        #expect(r.grid.pages[0].items[0].folder?.apps.map(\.name) == ["Notes"])
        #expect(titles(r.grid.pages[1]) == ["Safari"])
        #expect(r.skipped == ["Gone"])
        #expect(r.duplicates == ["Mail again"], "a second entry for one app")
        #expect(r.imported == 3)
    }

    @Test func foldersInsideFoldersGiveTheirAppsToTheOuterOne() {
        typealias Row = LaunchpadImporter.Row
        let items = [
            Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
            Row(id: 20, type: 2, parent: 10, ordering: 0), Row(id: 30, type: 3, parent: 20, ordering: 0),
            Row(id: 40, type: 4, parent: 30, ordering: 0), Row(id: 50, type: 2, parent: 30, ordering: 1),
            Row(id: 60, type: 3, parent: 50, ordering: 0), Row(id: 70, type: 4, parent: 60, ordering: 0),
        ]
        let apps = [40: LaunchpadImporter.AppRow(title: "Notes", bundleID: "com.apple.Notes"),
                    70: LaunchpadImporter.AppRow(title: "", bundleID: "com.apple.Maps")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [20: "Outer"], rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(titles(r.grid.pages[0]) == ["Outer"])
        #expect(r.grid.pages[0].items[0].folder?.apps.map(\.name) == ["Notes", "com.apple.Maps"], "an empty title isn't a name")
        #expect(r.imported == 2)
    }

    /// A damaged or crafted file can nest rows far deeper than Launchpad does: the import reads
    /// them all, in order, without running out of stack.
    @Test func deeplyNestedFoldersImportWithoutOverflowing() {
        typealias Row = LaunchpadImporter.Row
        let depth = 50_000
        var items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 2, type: 3, parent: 1, ordering: 0)]
        // Folders inside folders, an app halfway down and one at the bottom, after the deeper folder.
        for n in 0..<depth { items.append(Row(id: 10 + n, type: 2, parent: n == 0 ? 2 : 9 + n, ordering: 0)) }
        items.append(Row(id: 1_000_000, type: 4, parent: 10 + depth / 2, ordering: 1))
        items.append(Row(id: 1_000_001, type: 4, parent: 9 + depth, ordering: 0))
        items.append(Row(id: 1_000_002, type: 4, parent: 10, ordering: 1))
        let apps = [1_000_000: LaunchpadImporter.AppRow(title: "Middle", bundleID: "t.middle"),
                    1_000_001: LaunchpadImporter.AppRow(title: "Bottom", bundleID: "t.bottom"),
                    1_000_002: LaunchpadImporter.AppRow(title: "Top", bundleID: "t.top")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(r.grid.pages[0].items[0].folder?.apps.map(\.name) == ["Bottom", "Middle", "Top"])
        #expect(r.imported == 3)
    }

    @Test func aPageFullerThanTheGridSplitsInsteadOfShiftingTheNext() {
        typealias Row = LaunchpadImporter.Row
        // Two pages of three apps each, imported into a grid of two.
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0),
                     Row(id: 10, type: 3, parent: 1, ordering: 0), Row(id: 20, type: 3, parent: 1, ordering: 1)]
            + (0..<3).map { Row(id: 100 + $0, type: 4, parent: 10, ordering: $0) }
            + (0..<3).map { Row(id: 200 + $0, type: 4, parent: 20, ordering: $0) }
        var apps: [Int: LaunchpadImporter.AppRow] = [:]
        for i in 0..<3 {
            apps[100 + i] = LaunchpadImporter.AppRow(title: "W\(i)", bundleID: "com.w\(i)")
            apps[200 + i] = LaunchpadImporter.AppRow(title: "G\(i)", bundleID: "com.g\(i)")
        }
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [10: "Work", 20: "Games"],
                                        rows: 1, columns: 2) { "/Applications/\($0).app" }
        #expect(r.grid.pages.map(titles) == [["W0", "W1"], ["W2"], ["G0", "G1"], ["G2"]])
        #expect(r.grid.pages.map(\.title) == ["Work", "Work", "Games", "Games"])
    }

    @Test func emptyImportedPagesKeepTheirPositionAndTitle() {
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0),
                     Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 20, type: 3, parent: 1, ordering: 1),
                     Row(id: 30, type: 3, parent: 1, ordering: 2),
                     Row(id: 11, type: 4, parent: 10, ordering: 0),
                     Row(id: 31, type: 4, parent: 30, ordering: 0)]
        let apps = [11: LaunchpadImporter.AppRow(title: "First", bundleID: "com.first"),
                    31: LaunchpadImporter.AppRow(title: "Last", bundleID: "com.last")]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [20: "Reserved"],
                                             rows: 1, columns: 2) { "/Applications/\($0).app" }
        #expect(result.grid.pages.map(titles) == [["First"], [], ["Last"]])
        #expect(result.grid.pages[1].title == "Reserved")
    }

    @Test func savedPathsMustBeLastingApps() throws {
        let dir = tempDir("import-saved-paths")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Good.app", id: "com.good", in: dir)
        try makeFakeApp(".Trash/Temporary.app", id: "com.temporary", in: dir)
        let plain = dir.appendingPathComponent("NotAnApp")
        let plainPlist = plain.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: plainPlist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("<plist><dict><key>CFBundleIdentifier</key><string>com.invalid</string></dict></plist>".utf8).write(to: plainPlist)
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0)]
            + (0..<4).map { Row(id: 11 + $0, type: 4, parent: 10, ordering: $0) }
        let apps = [11: LaunchpadImporter.AppRow(title: "Good", bundleID: "com.good", customPath: dir.appendingPathComponent("Good.app").path),
                    12: LaunchpadImporter.AppRow(title: "Temporary", bundleID: "com.temporary", customPath: dir.appendingPathComponent(".Trash/Temporary.app").path),
                    13: LaunchpadImporter.AppRow(title: "Invalid", bundleID: "com.invalid", customPath: plain.path),
                    14: LaunchpadImporter.AppRow(title: "Bookmarked temporary", bundleID: "com.temporary",
                                                 bookmark: try dir.appendingPathComponent(".Trash/Temporary.app").bookmarkData())]
        let result = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                             keeps: LaunchpadImporter.isLastingCopy) { _ in nil }
        #expect(result.grid.allApps.map(\.name) == ["Good"])
        #expect(result.skipped == ["Temporary", "Invalid", "Bookmarked temporary"])
    }

    @Test func importedAppsTakeTheScansSpellingOfTheirPath() throws {
        // Launch Services gives Safari's cryptex path; the scan finds it through the
        // /Applications symlink. The grid must use the scan's, or the app shows up twice.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let real = dir.appendingPathComponent("Cryptex/Safari.app")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        let link = dir.appendingPathComponent("Safari.app")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0)]
        let apps = [11: LaunchpadImporter.AppRow(title: "Safari", bundleID: "com.apple.Safari")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                        installed: [link.path]) { _ in real.path }
        #expect(r.grid.allApps.map(\.path) == [link.path])
        let unknown = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7) { _ in real.path }
        #expect(unknown.grid.allApps.map(\.path) == [real.path], "an app the scan didn't find keeps its own path")
    }

    @Test func launchServicesCopiesInTheTrashOrOnOtherVolumesAreSkipped() throws {
        let dir = tempDir("lasting")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Kept.app", id: "com.kept", in: dir)
        let kept = dir.appendingPathComponent("Kept.app").path
        #expect(LaunchpadImporter.isLastingCopy(kept))
        #expect(!LaunchpadImporter.isLastingCopy(dir.appendingPathComponent("Gone.app").path), "deleted since")
        #expect(!LaunchpadImporter.isLastingCopy(NSHomeDirectory() + "/.Trash/Old.app"))
        #expect(!LaunchpadImporter.isLastingCopy("/Volumes/Backup/Applications/Old.app"))
        #expect(!LaunchpadImporter.isLastingCopy("/Volumes/Old 1.0/.Trashes/501/Old.app"))
        #expect(!LaunchpadImporter.isLastingCopy("/private/var/folders/x/T/AppTranslocation/ABC/d/Old.app"))
        let trash = dir.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try makeFakeApp("Old.app", id: "com.old", in: trash)
        let alias = dir.appendingPathComponent("Old.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: trash.appendingPathComponent("Old.app"))
        #expect(!LaunchpadImporter.isLastingCopy(alias.path), "a symlink must not hide a Trash copy")

        // Only for an app the scan didn't find: the database's own paths and the scan's copies stand.
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0), Row(id: 12, type: 4, parent: 10, ordering: 1)]
        let apps = [11: LaunchpadImporter.AppRow(title: "Kept", bundleID: "com.kept"),
                    12: LaunchpadImporter.AppRow(title: "Old", bundleID: "com.old")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                        keeps: LaunchpadImporter.isLastingCopy) {
            $0 == "com.kept" ? kept : "/Volumes/Old 1.0/Old.app"
        }
        #expect(r.grid.allApps.map(\.path) == [kept])
        #expect(r.skipped == ["Old"])
    }

    @Test func copiesSharingABundleIDAreToldApartByTheirBookmarks() throws {
        // Apple's table has no custom_path: Launch Services alone would give Xcode twice.
        let dir = tempDir("import")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: dir)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: dir)
        let xcode = dir.appendingPathComponent("Xcode.app"), beta = dir.appendingPathComponent("Xcode-beta.app")
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0), Row(id: 12, type: 4, parent: 10, ordering: 1)]
        let apps = [11: LaunchpadImporter.AppRow(title: "Xcode", bundleID: "com.apple.dt.Xcode", bookmark: try xcode.bookmarkData()),
                    12: LaunchpadImporter.AppRow(title: "Xcode-beta", bundleID: "com.apple.dt.Xcode", bookmark: try beta.bookmarkData())]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7) { _ in xcode.path }
        #expect(r.duplicates.isEmpty)
        #expect(r.grid.allApps.map { ($0.path as NSString).lastPathComponent } == ["Xcode.app", "Xcode-beta.app"])

        // A bookmark to an app deleted since falls back to the bundle ID.
        let gone = [11: LaunchpadImporter.AppRow(title: "Xcode", bundleID: "com.apple.dt.Xcode", bookmark: Data("junk".utf8))]
        let fallback = LaunchpadImporter.build(items: Array(items.prefix(3)), apps: gone, groupTitles: [:], rows: 5, columns: 7) { _ in xcode.path }
        #expect(fallback.grid.allApps.map(\.path) == [xcode.path])
    }

    @Test func categoriesHaveFriendlyNames() {
        #expect(AppCategory.name(for: "public.app-category.developer-tools") == "Developer Tools")
        #expect(AppCategory.name(for: "public.app-category.Utilities") == "Utilities")
        #expect(AppCategory.name(for: "public.app-category.puzzle-games") == "Games", "every kind of game")
        #expect(AppCategory.name(for: "public.app-category.finance") == "Productivity")
        #expect(AppCategory.name(for: "public.app-category.something-new") == AppCategory.other)
        #expect(AppCategory.name(for: nil) == AppCategory.other)
    }

    @Test func choosingAppsExcludesOneCopyByPathAndTheOnlyCopyByBundleID() {
        let xcode = installed("Xcode", id: "com.apple.dt.Xcode"), beta = installed("Xcode-beta", id: "com.apple.dt.Xcode")
        let notes = installed("Notes")
        var g = Grid(rows: 1, columns: 3, pages: [Page()])
        g.setExcluded(include: [], exclude: [beta, notes], among: [xcode, beta, notes])
        #expect(g.removedBundleIDs == [beta.path, notes.key])
        #expect(!g.isExcluded(xcode) && g.isExcluded(beta) && g.isExcluded(notes))

        g.setExcluded(include: [beta, notes], exclude: [], among: [xcode, beta, notes])
        #expect(g.removedBundleIDs.isEmpty)

        // Including one copy when the whole bundle ID was out keeps the other copy out.
        g.removedBundleIDs = [xcode.key]
        g.setExcluded(include: [beta], exclude: [], among: [xcode, beta])
        #expect(g.removedBundleIDs == [xcode.path])
    }

    @Test func copiesSharingABundleIDWithoutBookmarksAreToldApartByName() throws {
        // AppGrid's table: no bookmark nor custom_path, so the bundle ID is all there is.
        let dir = tempDir("import-appgrid")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: dir)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: dir)
        let xcode = dir.appendingPathComponent("Xcode.app"), beta = dir.appendingPathComponent("Xcode-beta.app")
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0), Row(id: 12, type: 4, parent: 10, ordering: 1),
                     Row(id: 13, type: 4, parent: 10, ordering: 2)]
        // The beta first, so Launch Services' answer (Xcode) would go to the wrong row.
        let apps = [11: LaunchpadImporter.AppRow(title: "Xcode-beta", bundleID: "com.apple.dt.Xcode"),
                    12: LaunchpadImporter.AppRow(title: "Xcode", bundleID: "com.apple.dt.Xcode"),
                    13: LaunchpadImporter.AppRow(title: "Xcode", bundleID: "com.apple.dt.Xcode")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                        installed: [xcode.path, beta.path]) { _ in xcode.path }
        #expect(r.grid.allApps.map { ($0.path as NSString).lastPathComponent } == ["Xcode-beta.app", "Xcode.app"])
        #expect(r.duplicates == ["Xcode"], "a row listed twice is still a duplicate")
    }

    @Test func aCopyNamedByALaterRowIsKeptForIt() throws {
        // The row whose title names no copy comes first: Launch Services' answer, or the first
        // unused copy, would take the copy the later row is named after.
        let dir = tempDir("import-named-later")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: dir)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: dir)
        let xcode = dir.appendingPathComponent("Xcode.app"), beta = dir.appendingPathComponent("Xcode-beta.app")
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0), Row(id: 12, type: 4, parent: 10, ordering: 1)]
        let apps = [11: LaunchpadImporter.AppRow(title: "Xcode 16 beta", bundleID: "com.apple.dt.Xcode"),
                    12: LaunchpadImporter.AppRow(title: "Xcode", bundleID: "com.apple.dt.Xcode")]
        for answer in [xcode.path, nil] {
            let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                            installed: [xcode.path, beta.path]) { _ in answer }
            #expect(r.grid.allApps.map { ($0.path as NSString).lastPathComponent } == ["Xcode-beta.app", "Xcode.app"])
            #expect(r.duplicates.isEmpty)
        }
    }

    @Test func theOneCopyTheScanFoundWinsOverLaunchServices() throws {
        let dir = tempDir("import-one-copy")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Foo.app", id: "com.test.Foo", in: dir)
        let foo = dir.appendingPathComponent("Foo.app")
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0)]
        let apps = [11: LaunchpadImporter.AppRow(title: "Foo", bundleID: "com.test.Foo")]
        let elsewhere = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                                installed: [foo.path]) { _ in "/Volumes/Foo 2.0/Foo.app" }
        #expect(elsewhere.grid.allApps.map(\.path) == [foo.path], "not the copy on a disk image")
        let unknown = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                              installed: [foo.path]) { _ in nil }
        #expect(unknown.grid.allApps.map(\.path) == [foo.path])
        #expect(unknown.skipped.isEmpty, "installed, so not skipped")
    }

    @Test func launchServicesOnlyPicksAmongTheScansCopies() throws {
        let dir = tempDir("import-copies")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: dir)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: dir)
        let xcode = dir.appendingPathComponent("Xcode.app"), beta = dir.appendingPathComponent("Xcode-beta.app")
        typealias Row = LaunchpadImporter.Row
        let items = [Row(id: 1, type: 1, parent: 0, ordering: 0), Row(id: 10, type: 3, parent: 1, ordering: 0),
                     Row(id: 11, type: 4, parent: 10, ordering: 0)]
        // A title naming neither copy, so the name doesn't decide.
        let apps = [11: LaunchpadImporter.AppRow(title: "Xcode (old)", bundleID: "com.apple.dt.Xcode")]
        let r = LaunchpadImporter.build(items: items, apps: apps, groupTitles: [:], rows: 5, columns: 7,
                                        installed: [xcode.path, beta.path]) { _ in "/Users/x/Library/Developer/Xcode.app" }
        #expect(r.grid.allApps.map(\.path) == [xcode.path])
    }
}
