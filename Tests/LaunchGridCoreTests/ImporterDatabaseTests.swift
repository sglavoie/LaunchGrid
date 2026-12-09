import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

extension ImporterTests {
    @Test func readsChangesStillInTheWriteAheadLog() throws {
        let url = try makeFixture()
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        // Keep a writer open with checkpointing off, as a running Dock or AppGrid would.
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        PRAGMA journal_mode=WAL;
        PRAGMA wal_autocheckpoint=0;
        INSERT INTO items VALUES (108,'',0,4,20,1);
        INSERT INTO apps VALUES (108,'Maps','com.apple.Maps',NULL,NULL,0,NULL);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        #expect(FileManager.default.fileExists(atPath: url.path + "-wal"))

        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(titles(r.grid.pages[1]) == ["Safari", "Maps"])
    }

    @Test func rejectsNonLaunchpadFiles() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("x-\(UUID().uuidString).db")
        var db: OpaquePointer?
        sqlite3_open(url.path, &db)
        sqlite3_exec(db, "CREATE TABLE foo (a);", nil, nil, nil)
        sqlite3_close(db)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: LaunchpadImporter.ImportError.self) {
            try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { _ in nil }
        }
    }

    @Test func usesCustomPathsAndRealIDsForManualApps() throws {
        let dir = tempDir("lp")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Tool.app", id: "t.tool", in: dir)
        try makeFakeApp("Elsewhere/Mail.app", id: "com.apple.mail", in: dir)
        let tool = dir.appendingPathComponent("Tool.app").path
        let mail = dir.appendingPathComponent("Elsewhere/Mail.app").path
        let url = dir.appendingPathComponent("db")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        // AppGrid's layout: a type-3 root with parent 0, and a custom_path column.
        let sql = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, custom_path VARCHAR);
        INSERT INTO items VALUES (1,'',0,3,0,0), (10,'',0,3,1,0);
        INSERT INTO items VALUES (100,'',0,4,10,0), (101,'',0,4,10,1), (102,'',0,4,10,2), (103,'',0,4,10,3);
        INSERT INTO apps VALUES (100,'Tool','manual_app_1a2b','\(tool)');
        INSERT INTO apps VALUES (101,'Ghost','manual_app_3c4d','/nonexistent/Ghost.app');
        INSERT INTO apps VALUES (102,'Mail','com.apple.mail','\(mail)');
        INSERT INTO apps VALUES (103,'Safari','com.apple.Safari',NULL);
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { "/Applications/\($0).app" }
        let apps = r.grid.allApps
        #expect(apps.map(\.name) == ["Tool", "Mail", "Safari"])
        #expect(apps.map(\.bundleID) == ["t.tool", "com.apple.mail", "com.apple.Safari"], "manual IDs are replaced by the bundle's")
        #expect(apps.map(\.path) == [tool, mail, "/Applications/com.apple.Safari.app"])
        #expect(r.skipped == ["Ghost"])
    }

    @Test func importsCopiesSharingABundleIDAndReportsTrueDuplicates() throws {
        let dir = tempDir("lp")
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeFakeApp("Xcode.app", id: "com.apple.dt.Xcode", in: dir)
        try makeFakeApp("Xcode-beta.app", id: "com.apple.dt.Xcode", in: dir)
        let xcode = dir.appendingPathComponent("Xcode.app").path
        let beta = dir.appendingPathComponent("Xcode-beta.app").path
        let url = dir.appendingPathComponent("db")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR, custom_path VARCHAR);
        INSERT INTO items VALUES (1,'',0,3,0,0), (10,'',0,3,1,0);
        INSERT INTO items VALUES (100,'',0,4,10,0), (101,'',0,4,10,1), (102,'',0,4,10,2);
        INSERT INTO apps VALUES (100,'Xcode','com.apple.dt.Xcode','\(xcode)');
        INSERT INTO apps VALUES (101,'Xcode-beta','com.apple.dt.Xcode','\(beta)');
        INSERT INTO apps VALUES (102,'Xcode again','com.apple.dt.Xcode','\(xcode)');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { _ in nil }
        #expect(r.grid.allApps.map(\.path) == [xcode, beta])
        #expect(r.imported == 2)
        #expect(r.skipped.isEmpty)
        #expect(r.duplicates == ["Xcode again"])
    }

    @Test func pageTitlesComeFromGroups() throws {
        let url = tempDir("lp").appendingPathExtension("db")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR);
        CREATE TABLE groups (item_id INTEGER PRIMARY KEY, category_id INTEGER, title VARCHAR);
        INSERT INTO items VALUES (1,'',0,1,0,0), (10,'',0,3,1,0), (11,'',0,3,1,1), (12,'',0,3,1,2);
        INSERT INTO items VALUES (100,'',0,4,10,0), (101,'',0,4,11,0), (102,'',0,4,12,0);
        INSERT INTO apps VALUES (100,'Mail','com.apple.mail'), (101,'Notes','com.apple.Notes'), (102,'Maps','com.apple.Maps');
        INSERT INTO groups VALUES (10,NULL,'Work'), (11,NULL,'');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(r.grid.pages.map(\.title) == ["Work", nil, nil], "an empty title is no title")
        #expect(r.grid.pages.map(titles) == [["Mail"], ["Notes"], ["Maps"]])
    }

    @Test func walHeaderChangesWhenTheLogIsReset() throws {
        let url = tempDir("lp").appendingPathExtension("db")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) } }
        #expect(LaunchpadImporter.walHeader(url.path + "-wal") == nil)
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let setup = "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (a); INSERT INTO t VALUES (1);"
        #expect(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
        let first = LaunchpadImporter.walHeader(url.path + "-wal")
        #expect(first?.count == 12)
        #expect(sqlite3_exec(db, "INSERT INTO t VALUES (2);", nil, nil, nil) == SQLITE_OK)
        #expect(LaunchpadImporter.walHeader(url.path + "-wal") == first, "appending keeps the header")
        #expect(sqlite3_exec(db, "PRAGMA wal_checkpoint(RESTART); INSERT INTO t VALUES (3);", nil, nil, nil) == SQLITE_OK)
        #expect(LaunchpadImporter.walHeader(url.path + "-wal") != first, "a reset log has new salts")
    }

    @Test func anUnlistableDatabaseFolderCannotSilentlyOmitItsLog() throws {
        let fm = FileManager.default
        let folder = tempDir("unlistable-db")
        let db = folder.appendingPathComponent("db")
        let copy = tempDir("unlistable-copy")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            chmod(folder.path, 0o700)
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: copy)
        }
        try Data("database".utf8).write(to: db)
        try Data(repeating: 0, count: 24).write(to: URL(fileURLWithPath: db.path + "-wal"))
        #expect(chmod(folder.path, 0o111) == 0)
        #expect((try? Data(contentsOf: db)) != nil, "the database itself is readable by name")
        #expect(throws: LaunchpadImporter.ImportError.self) {
            try LaunchpadImporter.copyDatabase(at: db, to: copy)
        }
    }

    /// A database reached through a symbolic link is copied, with its log beside the file it
    /// points to; the copy isn't the link, which would open the live database.
    @Test func aLinkedDatabaseIsCopiedNotLinked() throws {
        let fm = FileManager.default
        let folder = tempDir("linked-db")
        let real = folder.appendingPathComponent("real.db"), link = folder.appendingPathComponent("link.db")
        let copy = tempDir("linked-db-copy")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: folder)
            for suffix in ["", "-wal"] { try? fm.removeItem(atPath: copy.path + suffix) }
        }
        try Data("database".utf8).write(to: real)
        try Data(repeating: 1, count: 24).write(to: URL(fileURLWithPath: real.path + "-wal"))
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "real.db")
        try LaunchpadImporter.copyDatabase(at: link, to: copy)
        let type = try fm.attributesOfItem(atPath: copy.path)[.type] as? FileAttributeType
        #expect(type == .typeRegular)
        #expect(try Data(contentsOf: copy) == Data("database".utf8))
        #expect(fm.fileExists(atPath: copy.path + "-wal"), "the log beside the linked file comes too")
    }

    @Test func anUnreadableListedLogCannotBeImportedAsAbsent() throws {
        let fm = FileManager.default
        let folder = tempDir("unreadable-wal")
        let db = folder.appendingPathComponent("db")
        let wal = URL(fileURLWithPath: db.path + "-wal")
        let copy = tempDir("unreadable-wal-copy")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            chmod(wal.path, 0o600)
            try? fm.removeItem(at: folder)
            try? fm.removeItem(at: copy)
        }
        try Data("database".utf8).write(to: db)
        try Data(repeating: 0, count: 24).write(to: wal)
        #expect(chmod(wal.path, 0o000) == 0)
        #expect(throws: LaunchpadImporter.ImportError.self) {
            try LaunchpadImporter.copyDatabase(at: db, to: copy)
        }
    }

    @Test func aLogResetBetweenTheTwoCopiesIsCopiedAgain() throws {
        let url = tempDir("lp").appendingPathExtension("db")
        let copy = tempDir("lp-copy").appendingPathExtension("db")
        defer {
            for base in [url, copy] { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: base.path + suffix) } }
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let setup = "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (a); INSERT INTO t VALUES (1);"
        #expect(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
        func reset() { sqlite3_exec(db, "PRAGMA wal_checkpoint(RESTART); INSERT INTO t VALUES (2);", nil, nil, nil) }

        var resets = 0
        try LaunchpadImporter.copyDatabase(at: url, to: copy) { if resets == 0 { resets += 1; reset() } }
        #expect(LaunchpadImporter.walHeader(copy.path + "-wal") == LaunchpadImporter.walHeader(url.path + "-wal"),
                "the second try copied a matching pair")

        #expect(throws: LaunchpadImporter.ImportError.self, "a log reset every time is given up on") {
            try LaunchpadImporter.copyDatabase(at: url, to: copy, attempts: 3) { reset() }
        }
    }

    @Test func aLogCheckpointedAwayMidCopyIsNotAnError() throws {
        let url = tempDir("lp").appendingPathExtension("db")
        let copy = tempDir("lp-copy").appendingPathExtension("db")
        defer {
            for base in [url, copy] { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: base.path + suffix) } }
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let setup = "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (a); INSERT INTO t VALUES (1);"
        #expect(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
        var closed = false
        // Checkpointed and gone, as when the last connection closes (Apple's SQLite keeps the
        // file by default, so it is deleted here).
        try LaunchpadImporter.copyDatabase(at: url, to: copy) {
            guard !closed else { return }
            closed = true
            sqlite3_close(db)
            try? FileManager.default.removeItem(atPath: url.path + "-wal")
        }
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: copy.path + "-wal"))
    }

    @Test func survivesParentCycles() throws {
        let url = tempDir("lp").appendingPathExtension("db")
        defer { try? FileManager.default.removeItem(at: url) }
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let sql = """
        CREATE TABLE items (rowid INTEGER PRIMARY KEY ASC, uuid VARCHAR, flags INTEGER, type INTEGER, parent_id INTEGER NOT NULL, ordering INTEGER);
        CREATE TABLE apps (item_id INTEGER PRIMARY KEY, title VARCHAR, bundleid VARCHAR);
        INSERT INTO items VALUES (1,'',0,1,0,0), (2,'',0,1,3,0), (3,'',0,1,2,0), (4,'',0,1,4,0);  -- 2⇄3 cycle, 4 self-loop
        INSERT INTO items VALUES (5,'',0,3,2,0), (6,'',0,3,5,0), (7,'',0,3,6,0);
        UPDATE items SET parent_id = 7 WHERE rowid = 5;  -- page cycle 5→6→7→5
        INSERT INTO items VALUES (10,'',0,3,1,1), (100,'',0,4,10,0);
        INSERT INTO apps VALUES (100,'Mail','com.apple.mail');
        """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { "/Applications/\($0).app" }
        #expect(r.grid.allApps.map(\.name) == ["Mail"])
    }

    @Test func queryThrowsWhenSteppingFails() throws {
        var db: OpaquePointer?
        #expect(sqlite3_open(":memory:", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var rows = 0
        // The second row overflows abs() at step time, after one row came back fine.
        #expect(throws: LaunchpadImporter.ImportError.self) {
            try LaunchpadImporter.query(db!, "SELECT abs(x) FROM (SELECT 1 AS x UNION ALL SELECT -9223372036854775808)") { _ in rows += 1 }
        }
        #expect(rows == 1)
    }

    /// Runs against a copy of a real AppGrid database when one is supplied.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["APPGRID_FIXTURE"] != nil))
    func importsRealAppGridDatabase() throws {
        let url = URL(fileURLWithPath: ProcessInfo.processInfo.environment["APPGRID_FIXTURE"]!)
        let r = try LaunchpadImporter.importDatabase(at: url, rows: 5, columns: 7) { _ in nil }
        print("AppGrid import: \(r.grid.pages.count) pages, \(r.imported) apps, skipped \(r.skipped.count)")
        #expect(r.imported > 0)
        #expect(r.grid.allApps.count == Set(r.grid.allApps.map(\.path)).count)
    }
}
