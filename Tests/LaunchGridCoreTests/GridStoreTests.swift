import Foundation
import Testing
@testable import LaunchGridCore

@Suite struct GridStoreTests {
}

extension GridStoreTests {
    @Test(arguments: [
        #"{"items": null}"#,
        #"{"items": [{"type": "folder", "folder": {"apps": null}}]}"#,
    ])
    func nullLayoutListsCountAsDamageAlongsideReadableApps(page: String) throws {
        let json = #"{"pages": [\#(page), {"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}]}]}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(grid.allApps.map(\.name) == ["A"])
        #expect(skipped == 1, "the app must preserve and explain the partially read file")
    }

    @Test func emptyAndOmittedListsStillLoadWithoutDamage() throws {
        let json = #"{"pages": [{}, {"items": []}, {"items": [{"type": "folder", "folder": {}}, {"type": "folder", "folder": {"apps": []}}]}], "removedBundleIDs": null, "recentlyPruned": null}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(grid.allApps.isEmpty)
        #expect(skipped == 0)
    }

    @Test func anExclusionsOnlyFileKeepsReadableChoicesWhenOneIsDamaged() throws {
        let json = #"{"pages": [], "removedBundleIDs": ["com.test.a", 3, "com.test.b"]}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(grid.allApps.isEmpty)
        #expect(grid.removedBundleIDs == ["com.test.a", "com.test.b"])
        #expect(skipped == 1)
    }

    @Test func oneDamagedRestorationRecordKeepsTheOtherRecords() throws {
        let page = Page()
        let records = ["A", "B"].enumerated().map { index, name in
            PrunedApp(app: app(name), prunedAt: Date(timeIntervalSinceReferenceDate: 1000),
                      pageID: page.id, index: index)
        }
        let encoded = try GridStore.encode(Grid(pages: [page], recentlyPruned: records))
        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var recent = try #require(json["recentlyPruned"] as? [[String: Any]])
        recent.insert(["app": ["name": "Missing path"]], at: 1)
        json["recentlyPruned"] = recent

        let (decoded, skipped) = try GridStore.decodeCountingSkipped(JSONSerialization.data(withJSONObject: json))
        #expect(decoded.recentlyPruned.map(\.app.id) == records.map(\.app.id))
        #expect(skipped == 1, "the damaged file must be copied before a save")
    }

    @Test func readableExclusionsDoNotHideAnEntirelyUnreadableLayout() {
        let json = #"{"pages": [{"items": [{"type": "app", "app": {"name": "No path"}}]}], "removedBundleIDs": ["com.test.a"]}"#
        #expect(throws: GridFileError.self) { try GridStore.decode(Data(json.utf8)) }
    }

    @Test func aFileWithNoReadableEntryIsBrokenNotEmpty() {
        let json = #"{"version": 1, "pages": [{"items": [{"type": "app", "app": {"name": "No path"}}, {"type": "nope"}]}]}"#
        #expect {
            try GridStore.decode(Data(json.utf8))
        } throws: { error in
            if case GridFileError.invalid = error { true } else { false }
        }
        let empty = #"{"version": 1, "pages": [{"items": []}]}"#
        #expect((try? GridStore.decode(Data(empty.utf8)))?.allApps.isEmpty == true, "an empty layout is still one")
    }

    @Test func jsonRoundTrip() throws {
        var g = Grid(rows: 4, columns: 6, pages: [Page(title: "Work", items: [.app(app("A")), .app(app("B"))])])
        g.group([g.pages[0].items[1].id], name: "Folder")
        g.removedBundleIDs = ["com.gone"]
        let data = try GridStore.encode(g)
        #expect(try GridStore.decode(data) == g)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("grid.json")
        let store = GridStore(url: url)
        try store.save(g)
        #expect(try store.load() == g)
    }

    @Test func rejectsCorruptJSON() {
        #expect(throws: GridFileError.self) { try GridStore.decode(Data("{\"rows\": 5, \"pages\": [".utf8)) }
        #expect(throws: GridFileError.self) { try GridStore.decode(Data(#"{"pages": [{"items": [{"type": "nope"}]}]}"#.utf8)) }
    }

    @Test func aNewerVersionWrittenAsTextIsStillNewer() {
        #expect {
            try GridStore.decode(Data(#"{"version": "\#(Grid.currentVersion + 1)", "rows": 5, "columns": 7, "pages": []}"#.utf8))
        } throws: { error in
            if case GridFileError.unsupportedVersion(Grid.currentVersion + 1) = error { true } else { false }
        }
    }

    @Test func aVersionThatIsNotAWholeNumberIsNeverReadAsOne() {
        func error(_ version: String) -> GridFileError? {
            let json = #"{"version": \#(version), "rows": 5, "columns": 7, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}]}]}"#
            do { _ = try GridStore.decode(Data(json.utf8)); return nil } catch { return error as? GridFileError }
        }
        for newer in [#""2.1""#, "2.5", "1e40"] {
            guard case .unsupportedVersion = error(newer) else { Issue.record("\(newer) isn't newer"); continue }
        }
        for broken in [#"{"major": 2}"#, #""one""#, "0.5", "1.5", "[1]"] {
            guard case .invalid = error(broken) else { Issue.record("\(broken) isn't invalid"); continue }
        }
        #expect(error("null") == nil, "an empty version is version 1")
        #expect(error("1.0") == nil)
    }

    @Test func anUnreadableRemovedAppIsSkippedNotTheWholeFile() throws {
        let json = #"{"version": 1, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}]}], "removedBundleIDs": ["com.test.x", 3]}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(grid.removedBundleIDs == ["com.test.x"])
        #expect(skipped == 1)
    }

    @Test func aMalformedIDOrNameKeepsTheEntry() throws {
        let json = #"""
        {"version": 1, "pages": [
          {"id": "nope", "title": 3, "items": [{"type": "app", "app": {"id": 7, "path": "/Applications/A.app", "name": ["A"]}}]},
          {"items": [{"type": "folder", "folder": {"id": "x", "name": false, "apps": [{"path": "/Applications/B.app", "displayName": 1}]}}]}
        ]}
        """#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(skipped == 0)
        #expect(grid.rows == 5)
        #expect(grid.pages.count == 2)
        #expect(grid.pages[0].title == nil)
        #expect(grid.allApps.map(\.path) == ["/Applications/A.app", "/Applications/B.app"])
        #expect(Set(grid.pages.map(\.id)).count == 2)
    }

    /// An empty layout with exclusions isn't broken because one restoration record or
    /// search-only action is damaged: it loads without it. With nothing else, it's broken.
    @Test func aDamagedRestorationRecordDoesntBreakAnEmptyLayout() throws {
        for list in [#""recentlyPruned": [{"app": 3}]"#, #""hiddenActions": [{"kind": false}]"#] {
            let json = #"{"version": 1, "hasCreatedLayout": true, "pages": [{"items": []}], "removedBundleIDs": ["com.test.x"], \#(list)}"#
            let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
            #expect(skipped == 1, "\(list)")
            #expect(grid.removedBundleIDs == ["com.test.x"])
            let bare = #"{"version": 1, "pages": [{"items": []}], \#(list)}"#
            #expect(throws: GridFileError.self, "\(list)") { try GridStore.decode(Data(bare.utf8)) }
        }
    }

    /// A size that's there but unreadable is damage: read as the default, it would cut every
    /// page that no longer fits and be saved over the file. Whole numbers as text read.
    @Test func anUnreadableSizeIsRejected() throws {
        for size in [#""rows": "five""#, #""rows": 8.5"#, #""columns": null"#, #""rows": {}"#] {
            let data = Data(#"{"version": 1, \#(size), "pages": []}"#.utf8)
            #expect(throws: GridFileError.self, "\(size)") { try GridStore.decode(data) }
        }
        let text = try GridStore.decode(Data(#"{"version": 1, "rows": "8", "columns": 8, "pages": []}"#.utf8))
        #expect(text.rows == 8 && text.columns == 8)
        let missing = try GridStore.decode(Data(#"{"version": 1, "pages": []}"#.utf8))
        #expect(missing.rows == 5 && missing.columns == 7)
    }

    @Test func rejectsOutOfRangeSize() {
        let data = Data(#"{"version": 1, "rows": 51, "columns": 7, "pages": []}"#.utf8)
        #expect(throws: GridFileError.self) { try GridStore.decode(data) }
        // Below 1 too, though the in-memory grid raises its size to 1.
        for size in [#""rows": 0, "columns": 7"#, #""rows": 5, "columns": -3"#] {
            let small = Data(#"{"version": 1, \#(size), "pages": [{"items": [{"type": "app", "path": "/Applications/A.app"}]}]}"#.utf8)
            #expect(throws: GridFileError.self, "\(size)") { try GridStore.decode(small) }
        }
    }

    /// In memory only: a file with that size is damaged and rejected (`rejectsOutOfRangeSize`).
    @Test func zeroSizeIsClampedToOne() {
        let g = Grid(rows: 0, columns: -3)
        #expect(g.rows == 1 && g.columns == 1)
    }

    @Test func saveKeepsThePreviousSaveAsABackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let first = Grid(rows: 2, columns: 2, pages: [Page(items: [.app(app("A"))])])
        var second = first
        second.pages[0].items.append(.app(app("B")))
        try store.save(first)
        #expect(throws: (any Error).self) { try store.loadBackup() }
        try store.save(second)
        #expect(try store.load() == second)
        #expect(try store.loadBackup() == first)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty, "the temporary file is renamed into place")
    }

    @Test func savingPreservesLayoutPermissions() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try store.save(Grid())
        #expect((try fm.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        try fm.setAttributes([.posixPermissions: 0o640], ofItemAtPath: store.url.path)
        try store.save(Grid(rows: 2, columns: 2))
        #expect((try fm.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? NSNumber)?.intValue == 0o640)
    }

    @Test func aFailedSavePreservesTheEarlierBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let first = Grid(pages: [Page(items: [.app(app("A"))])])
        let second = Grid(pages: [Page(items: [.app(app("B"))])])
        let third = Grid(pages: [Page(items: [.app(app("C"))])])
        try store.save(first)
        try store.save(second)

        #expect(throws: CocoaError.self) {
            try store.save(third, refreshingBackup: true, now: Date()) { _, _ in
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(try store.load() == second)
        #expect(try store.loadBackup() == first)
        let leftovers = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test func anUnflushedCopyCannotReplaceTheBackup() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let first = Grid(rows: 1, columns: 1)
        let second = Grid(rows: 2, columns: 2)
        let third = Grid(rows: 3, columns: 3)
        try store.save(first)
        try store.save(second)

        var warning: Error?
        let refreshed = try store.save(third, refreshingBackup: true, now: Date(), flushBackup: { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        }, onBackupFailure: { warning = $0 }, write: GridStore.writeDurably)
        #expect(!refreshed)
        #expect((warning as? CocoaError)?.code == .fileWriteOutOfSpace)
        #expect(try store.load() == third, "the layout can still be saved")
        #expect(try store.loadBackup() == first, "an unflushed copy cannot replace it")
        #expect(try fm.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.hasSuffix(".tmp") })
    }

    @Test func anUnflushedDailyCopyIsNotKeptAndIsRetried() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try store.save(Grid(rows: 1, columns: 1))
        try store.save(Grid(rows: 2, columns: 2))
        let day = try #require(Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: Date()))

        // The staged backup flushes; the daily copy, flushed second, doesn't.
        var flushes = 0
        try store.save(Grid(rows: 3, columns: 3), refreshingBackup: true, now: day, flushBackup: { url in
            flushes += 1
            if flushes > 1 { throw CocoaError(.fileWriteOutOfSpace) }
            try GridStore.flushFile(url)
        }, write: GridStore.writeDurably)
        #expect(flushes == 2)
        #expect(!fm.fileExists(atPath: store.dailyBackupURL(day: GridStore.day(of: day)).path))
        #expect(try fm.contentsOfDirectory(atPath: dir.path).allSatisfy { !$0.hasSuffix(".tmp") })

        // The next refresh that day tries again, and keeps a whole copy.
        try store.save(Grid(rows: 4, columns: 4), now: day)
        let copy = try Data(contentsOf: store.dailyBackupURL(day: GridStore.day(of: day)))
        #expect(try GridStore.decode(copy).rows == 2, "the backup the fourth save replaced")
    }
}
