import Foundation
import Testing
@testable import LaunchGridCore

extension GridStoreTests {
    @Test func repairingPartlyReadableFileKeepsTheLastGoodBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let good = Grid(pages: [Page(items: [.app(app("A"))])])
        try store.save(good)
        try store.save(Grid(pages: [Page(items: [.app(app("B"))])]))

        let damaged = #"{"version":1,"pages":[{"items":[{"type":"app","app":{"path":"/Applications/B.app"}},{"type":"app","app":{"name":"No path"}}]}]}"#
        try Data(damaged.utf8).write(to: store.url)
        let repaired = try store.loadCountingSkipped()
        #expect(repaired.skipped == 1)
        #expect(try !store.save(repaired.grid))
        #expect(try store.load() == repaired.grid)
        #expect(try store.loadBackup() == good)
    }

    @Test func versionOneAsTextLoadsAndZeroIsRejected() throws {
        #expect(try GridStore.decode(Data(#"{"version": "1", "rows": 2, "columns": 2, "pages": []}"#.utf8)).rows == 2)
        #expect(throws: GridFileError.self) { try GridStore.decode(Data(#"{"version": 0, "pages": []}"#.utf8)) }
    }

    @Test func encodingTheSameGridTwiceWritesTheSameBytes() throws {
        let g = Grid(removedBundleIDs: Set((0..<20).map { "com.test.\($0)" }))
        let once = try GridStore.encode(g)
        #expect(try GridStore.encode(GridStore.decode(once)) == once)
    }

    @Test func saveCanKeepAnOlderBackupAndSweepsLeftoverTemporaryFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try store.save(Grid(rows: 1, columns: 1))
        #expect(try store.save(Grid(rows: 2, columns: 2)), "the first file becomes the backup")
        #expect(try !store.save(Grid(rows: 3, columns: 3), refreshingBackup: false))
        #expect(try store.loadBackup().rows == 1, "older than the save before this one")

        let stray = dir.appendingPathComponent(".grid.json.\(UUID().uuidString).tmp")
        try Data("half".utf8).write(to: stray)
        try store.save(Grid(rows: 4, columns: 4))
        #expect(!FileManager.default.fileExists(atPath: stray.path), "left by a save cut short")
        #expect(try store.loadBackup().rows == 3)
    }

    @Test func temporaryFileCleanupLeavesUnrelatedFilesAndLinksAlone() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try store.save(Grid())
        let contents = Data("keep me".utf8)
        let unrelated = [".grid.json.notes.tmp", ".grid.json.bak.manual.tmp", ".other.json.\(UUID().uuidString).tmp"]
        for name in unrelated { try contents.write(to: dir.appendingPathComponent(name)) }
        let link = dir.appendingPathComponent(".grid.json.\(UUID().uuidString).tmp")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir.appendingPathComponent(unrelated[0]))
        let directory = dir.appendingPathComponent(".grid.json.\(UUID().uuidString).tmp")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        let leftovers = [".grid.json.\(UUID().uuidString).tmp", ".grid.json.bak.\(UUID().uuidString).tmp"]
        for name in leftovers { try contents.write(to: dir.appendingPathComponent(name)) }

        try store.save(Grid(rows: 2))

        for name in unrelated { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == contents) }
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == dir.appendingPathComponent(unrelated[0]).path)
        #expect(fm.fileExists(atPath: directory.path))
        for name in leftovers { #expect(!fm.fileExists(atPath: dir.appendingPathComponent(name).path)) }
    }

    @Test func theFirstBackupOfEachDayIsKeptForAFewDays() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let day: TimeInterval = 24 * 60 * 60
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try store.save(Grid(rows: 1, columns: 1), now: start)
        try store.save(Grid(rows: 2, columns: 2), now: start)
        #expect(store.dailyBackups.isEmpty, "no backup to copy before this one")
        // Later saves the same day leave the day's copy as it was.
        try store.save(Grid(rows: 3, columns: 3), now: start)
        try store.save(Grid(rows: 4, columns: 4), now: start)
        #expect(store.dailyBackups.map(\.lastPathComponent) == ["grid.backup-\(GridStore.day(of: start)).json"])
        #expect(try GridStore(url: store.dailyBackups[0]).load().rows == 1, "the backup as the day began")
        #expect(try store.loadBackup().rows == 3)

        for n in 1...4 { try store.save(Grid(rows: 4 + n, columns: 1), now: start + Double(n) * day) }
        #expect(store.dailyBackups.count == GridStore.dailyBackupsKept)
        #expect(store.dailyBackups.last?.lastPathComponent == "grid.backup-\(GridStore.day(of: start + 4 * day)).json")
        #expect(!store.dailyBackups.contains { $0.lastPathComponent.contains(GridStore.day(of: start)) }, "the oldest go")
        #expect(try store.load().rows == 8)
    }

    /// A copy dated after today (the clock was once set ahead) doesn't count against the days
    /// kept: today's copy and the two before it stay, and the later one is left alone.
    @Test func aDailyBackupDatedLaterDoesntPushOutTodays() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let day: TimeInterval = 24 * 60 * 60
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try store.save(Grid(rows: 1, columns: 1), now: start)
        let later = (0..<3).map { store.dailyBackupURL(day: GridStore.day(of: start + Double(100 + $0) * day)) }
        for url in later { try Data("{}".utf8).write(to: url) }
        for n in 1...5 { try store.save(Grid(rows: 1 + n, columns: 1), now: start + Double(n) * day) }
        let kept = (3...5).map { store.dailyBackupURL(day: GridStore.day(of: start + Double($0) * day)) }
        #expect(store.dailyBackups.map(\.lastPathComponent) == (kept + later).map(\.lastPathComponent))
    }

    @Test func dailyBackupRotationLeavesOtherFilesAndDirectoriesAlone() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
        try store.save(Grid(), now: start)
        let manualNames = ["grid.backup-0000-manual.json", "grid.backup-latest.json", "grid.backup-.json",
                           "grid.backup-2000-02-30.json", "grid.backup-9999-99-99.json"]
        let contents = Data("Keep this manual backup".utf8)
        for name in manualNames { try contents.write(to: dir.appendingPathComponent(name)) }
        let folder = dir.appendingPathComponent("grid.backup-2000-01-01.json")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try contents.write(to: folder.appendingPathComponent("keep.txt"))

        for day in 0...5 { try store.save(Grid(), now: start + Double(day) * 86400) }

        #expect(store.dailyBackups.count == GridStore.dailyBackupsKept)
        #expect(store.dailyBackups.map(\.lastPathComponent) == (3...5).map {
            "grid.backup-\(GridStore.day(of: start + Double($0) * 86400)).json"
        })
        for name in manualNames { #expect(try Data(contentsOf: dir.appendingPathComponent(name)) == contents) }
        #expect(try Data(contentsOf: folder.appendingPathComponent("keep.txt")) == contents)
    }

    @Test func saveKeepsASymlinkedFileASymlink() throws {
        let fm = FileManager.default
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: dir) }
        let real = dir.appendingPathComponent("dotfiles/grid.json")
        let link = dir.appendingPathComponent("support/grid.json")
        try fm.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: real)

        let g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(app("A"))])])
        try GridStore(url: link).save(g)
        #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == real.path)
        #expect(try GridStore(url: real).load() == g)
        try GridStore(url: link).save(Grid(rows: 3, columns: 3))
        #expect(try GridStore(url: real).load().rows == 3, "later saves land in the target too")
    }

    @Test func recentlyPrunedRoundTripsAndOldFilesStillLoad() throws {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("A"))])])
        g.recentlyPruned = [PrunedApp(app: app("B"), prunedAt: Date(timeIntervalSinceReferenceDate: 1000),
                                      pageID: g.pages[0].id, index: 1, folderID: UUID(), folderName: "F", folderIndex: 0)]
        #expect(try GridStore.decode(GridStore.encode(g)) == g)
        let old = Data(#"{"version": 1, "rows": 1, "columns": 2, "pages": [], "removedBundleIDs": []}"#.utf8)
        #expect(try GridStore.decode(old).recentlyPruned.isEmpty)
    }

    @Test func repeatedItemIDsGetFreshOnes() throws {
        let id = UUID()
        let a = AppRef(id: id, bundleID: "com.test.a", path: "/Applications/A.app")
        let b = AppRef(id: id, bundleID: "com.test.b", path: "/Applications/B.app")
        let c = AppRef(id: id, bundleID: "com.test.c", path: "/Applications/C.app")
        let g = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(a), .folder(Folder(id: id, name: "F", apps: [b, c]))])])
        var decoded = try GridStore.decode(GridStore.encode(g))
        let ids = [decoded.pages[0].items[0].id, decoded.pages[0].items[1].id] + (decoded.pages[0].items[1].folder?.apps.map(\.id) ?? [])
        #expect(ids.count == 4 && Set(ids).count == 4)
        #expect(ids[0] == id, "the first keeps its ID")
        #expect(decoded.allApps.map(\.name) == ["A", "B", "C"])
        decoded.remove([id])
        #expect(decoded.allApps.map(\.name) == ["B", "C"], "an ID now means one item")
    }

    @Test func repeatedPageIDsGetFreshOnes() throws {
        let id = UUID()
        let g = Grid(rows: 2, columns: 2, pages: [Page(id: id, items: [.app(app("A"))]), Page(id: id, items: [.app(app("B"))])])
        let decoded = try GridStore.decode(GridStore.encode(g))
        #expect(decoded.pages[0].id == id)
        #expect(decoded.pages[1].id != id)
    }

    @Test(arguments: [false, true])
    func restoredAppsCannotReuseAnotherTilesID(collidesWithVisibleApp: Bool) throws {
        let a = app("A")
        var b = app("B"), c = app("C")
        b.id = collidesWithVisibleApp ? a.id : b.id
        c.id = b.id
        let page = Page(items: [.app(a)])
        let now = Date()
        let g = Grid(pages: [page], recentlyPruned: [
            PrunedApp(app: b, prunedAt: now, pageID: page.id, index: 1),
            PrunedApp(app: c, prunedAt: now, pageID: page.id, index: 2),
        ])
        var decoded = try GridStore.decode(GridStore.encode(g))
        _ = Reconciler.reconcile(&decoded, installed: [a, b, c].map(InstalledApp.init),
                                autoAdd: false, now: now + 1)

        #expect(decoded.allApps.map(\.name) == ["A", "B", "C"])
        #expect(Set(decoded.allApps.map(\.id)).count == 3)
        let restored = try #require(decoded.allApps.first { $0.name == "B" })
        decoded.remove([restored.id])
        #expect(decoded.allApps.map(\.name) == ["A", "C"], "removing one restored tile must not remove another")
    }

    @Test func restoredAppsCannotReuseTheirRecreatedFoldersID() throws {
        var b = app("B")
        let c = app("C"), folderID = UUID(), page = Page()
        b.id = folderID
        let now = Date()
        let g = Grid(pages: [page], recentlyPruned: [b, c].enumerated().map { index, ref in
            PrunedApp(app: ref, prunedAt: now, pageID: page.id, index: 0,
                      folderID: folderID, folderName: "Work", folderIndex: index, folderEmptied: true)
        })
        var decoded = try GridStore.decode(GridStore.encode(g))
        _ = Reconciler.reconcile(&decoded, installed: [b, c].map(InstalledApp.init),
                                autoAdd: false, now: now + 1)

        let restored = try #require(decoded.folder(folderID)?.apps.first)
        #expect(restored.id != folderID)
        decoded.remove([restored.id])
        #expect(decoded.folder(folderID)?.apps == [c], "removing a restored app must leave its folder and siblings")
    }

    @Test(arguments: [false, true], [false, true])
    func aRecreatedFolderCannotReuseALiveItemsID(collidesWithPage: Bool, returnsSeparately: Bool) throws {
        let a = app("A"), b = app("B"), c = app("C"), page = Page()
        let folderID = collidesWithPage ? page.id : a.id
        let now = Date()
        let g = Grid(pages: [Page(id: page.id, items: [.app(a)])], recentlyPruned: [b, c].enumerated().map { index, ref in
            PrunedApp(app: ref, prunedAt: now, pageID: page.id, index: 1,
                      folderID: folderID, folderName: "Work", folderIndex: index, folderEmptied: true)
        })
        var decoded = try GridStore.decode(GridStore.encode(g))
        if returnsSeparately {
            _ = Reconciler.reconcile(&decoded, installed: [a, b].map(InstalledApp.init),
                                    autoAdd: false, now: now + 1)
            decoded = try GridStore.decode(GridStore.encode(decoded))
        }
        _ = Reconciler.reconcile(&decoded, installed: [a, b, c].map(InstalledApp.init),
                                autoAdd: false, now: now + 2)

        let folders = decoded.pages.flatMap { $0.items.compactMap(\.folder) }
        #expect(folders.count == 1, "the returning apps share one recreated folder")
        #expect(folders.first?.apps.map(\.name) == ["B", "C"])
        #expect(folders.first?.id != folderID)
        decoded.remove([a.id])
        #expect(decoded.allApps.map(\.name) == ["B", "C"], "removing the visible app must not remove the recreated folder")
    }

    @Test func recreatedPagesKeepTheirOrderWhenTheirIDsCollideWithLiveItems() throws {
        let a = app("A"), b = app("B"), c = app("C")
        let folder = Folder(name: "Work", apps: [a])
        let page = Page(items: [.folder(folder)])
        let now = Date()
        let g = Grid(pages: [page], recentlyPruned: [
            PrunedApp(app: b, prunedAt: now, pageID: a.id, index: 0,
                      pageEmptied: true, pageIndex: 1, pageTitle: "Second", pageBefore: [page.id]),
            PrunedApp(app: c, prunedAt: now, pageID: folder.id, index: 0,
                      pageEmptied: true, pageIndex: 1, pageTitle: "Third", pageBefore: [page.id, a.id]),
        ])
        var decoded = try GridStore.decode(GridStore.encode(g))
        _ = Reconciler.reconcile(&decoded, installed: [a, b, c].map(InstalledApp.init),
                                autoAdd: false, now: now + 1)

        #expect(decoded.pages.map(\.title) == [nil, "Second", "Third"])
        #expect(decoded.allApps.map(\.name) == ["A", "B", "C"])
        let ids = decoded.pages.map(\.id) + [folder.id] + decoded.allApps.map(\.id)
        #expect(Set(ids).count == ids.count)
    }

    @Test func anUnreadableEntrySkipsOnlyItself() throws {
        let json = #"""
        {"rows": 2, "columns": 2, "pages": [
          {"items": [
            {"type": "app", "app": {"path": "/Applications/A.app", "name": "A"}},
            {"type": "app", "app": {"name": "No path"}},
            {"type": "widget", "widget": {}},
            {"type": "folder", "folder": {"name": "F", "apps": [{"name": "Broken"}, {"path": "/Applications/B.app"}]}}
          ]},
          "not a page",
          {"items": [{"type": "app", "app": {"path": "/Applications/C.app"}}]}
        ]}
        """#
        let g = try GridStore.decode(Data(json.utf8))
        #expect(g.pages.map(titles) == [["A", "F"], ["C"]])
        #expect(g.pages[0].items[1].folder?.apps.map(\.name) == ["B"])
    }

    @Test func rejectsNewerVersion() {
        let data = #"{"version": 99, "rows": 5, "columns": 7, "pages": [], "removedBundleIDs": []}"#.data(using: .utf8)!
        #expect(throws: GridFileError.self) { try GridStore.decode(data) }
    }

    @Test func missingVersionDecodesAsV1AndNormalizes() throws {
        let json = #"{"rows": 1, "columns": 1, "pages": [{"id": "8F0E4C1B-5B0B-4E5E-8D7B-1D2E3F4A5B6C", "items": [{"type": "app", "app": {"id": "1F0E4C1B-5B0B-4E5E-8D7B-1D2E3F4A5B6C", "path": "/Applications/A.app", "name": "A"}}, {"type": "app", "app": {"id": "2F0E4C1B-5B0B-4E5E-8D7B-1D2E3F4A5B6C", "path": "/Applications/B.app", "name": "B"}}]}], "removedBundleIDs": []}"#
        let g = try GridStore.decode(json.data(using: .utf8)!)
        #expect(g.version == Grid.currentVersion, "read as version 1, saved as the current one")
        #expect(g.pages.count == 2) // overflow spilled
    }
}
