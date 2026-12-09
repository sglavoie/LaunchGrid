import AppKit
import Observation
import SwiftUI
import LaunchGridCore

/// Writes the layout on one serial queue, so saves land in the order they were made: one
/// made at once (when quitting) waits for those under way instead of racing them.
final class LayoutWriter: @unchecked Sendable {
    struct WriteResult: Sendable {
        var error: Error?
        var backupError: Error?
        var backupRefreshed = false
    }
    /// The backup is refreshed at the first save of a run and then at most this often, so a
    /// change to regret (an import, a sort) doesn't reach it with the very next edit.
    static let backupInterval: TimeInterval = 10 * 60

    let store: GridStore
    /// Not private, so tests can line work up between two saves.
    let queue = DispatchQueue(label: "com.sglavoie.launchgrid.save", qos: .utility)
    /// When a save last refreshed the backup; only read and written on `queue`.
    var lastBackup: Date?
    /// The clock for `backupInterval`, for tests.
    let now: @Sendable () -> Date

    init(store: GridStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    /// Saves now, after any save still under way; reports layout and backup results separately.
    func save(_ grid: Grid) -> WriteResult {
        queue.sync { write(grid) }
    }

    func saveInBackground(_ grid: Grid, done: @escaping @Sendable (WriteResult) -> Void) {
        queue.async { done(self.write(grid)) }
    }

    #if !APP_STORE
    /// Seconds each save waits before writing, so the debug scripts can see one under way.
    let debugDelay = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_SAVE_DELAY"].flatMap(Double.init)
    #endif

    func write(_ grid: Grid) -> WriteResult {
        #if !APP_STORE
        if let debugDelay { Thread.sleep(forTimeInterval: debugDelay) }
        #endif
        let refreshBackup = lastBackup.map { now().timeIntervalSince($0) >= Self.backupInterval } ?? true
        do {
            var backupError: Error?
            let refreshed = try store.save(grid, refreshingBackup: refreshBackup, now: now()) { backupError = $0 }
            if refreshed { lastBackup = now() }
            return WriteResult(error: nil, backupError: backupError, backupRefreshed: refreshed)
        } catch {
            return WriteResult(error: error)
        }
    }
}
