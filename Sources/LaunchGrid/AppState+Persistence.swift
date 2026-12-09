import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Persistence

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveInBackground()
        }
    }

    /// Saves the grid now, unless it is unchanged since the last save; false when that failed.
    /// Waits for the disk, so it is for quitting; `saveInBackground` doesn't hold up the screen.
    @discardableResult
    func saveNow(reportingFailure: Bool = true) -> Bool {
        guard let generation = prepareSave(reportingFailure: reportingFailure) else { return lastSaveError == nil }
        let grid = grid
        lastWriteSerial &+= 1
        let serial = lastWriteSerial
        return finishSave(generation, serial: serial, grid: grid, result: writer.save(grid), reportingFailure: reportingFailure)
    }

    /// How many times `saveInBackground` was called, for the debug script's "hidetwice".
    static var debugBackgroundSaves = 0

    /// `saveNow` with the writing done off the main thread; `done` gets whether it worked.
    func saveInBackground(reportingFailure: Bool = true, done: (@MainActor (Bool) -> Void)? = nil) {
        Self.debugBackgroundSaves += 1
        guard let generation = prepareSave(reportingFailure: reportingFailure) else {
            done?(lastSaveError == nil)
            return
        }
        let grid = grid
        lastWriteSerial &+= 1
        let serial = lastWriteSerial
        writer.saveInBackground(grid) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // Not inside `done?(…)`: with no `done`, that would skip recording the save.
                let saved = self.finishSave(generation, serial: serial, grid: grid, result: result, reportingFailure: reportingFailure)
                done?(saved)
            }
        }
    }

    /// The generation to save, or nil when there is nothing to write: the grid is unchanged
    /// since the last save, or saving is blocked (which sets `lastSaveError`).
    func prepareSave(reportingFailure: Bool) -> Int? {
        lastSaveError = nil
        lastSaveFailureDetail = nil
        saveTask?.cancel()
        // Before the first layout, exclusions chosen in the welcome window, actions made from
        // the menu bar and a grid size picked in Settings are still worth keeping, and so is
        // emptying them: the file on disk would otherwise keep the last one.
        let defaultSize = Grid()
        guard hasGridFile || !grid.allApps.isEmpty || !grid.allActions.isEmpty || !grid.removedBundleIDs.isEmpty
                || grid.rows != defaultSize.rows || grid.columns != defaultSize.columns || store.exists else { return nil }
        if savesBlocked {
            guard !store.exists else {
                NSLog("LaunchGrid: not saving over the layout that couldn't be read")
                let detail = savesBlockedDetail ?? String(localized: "LaunchGrid won't replace \(store.url.lastPathComponent), the saved layout it couldn't read. Move that file elsewhere and your changes will be saved.")
                // Not saved, so quitting asks first, as for any other failed save.
                lastSaveError = CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: detail])
                lastSaveFailureDetail = detail
                if reportingFailure { reportSaveFailure(detail) }
                return nil
            }
            savesBlocked = false // moved out of the way since
            savesBlockedDetail = nil
        }
        // A partially loaded grid can have the same generation as the file, even though
        // recovery blocked writing it. Report that block before claiming it is saved.
        if savedGeneration == gridGeneration && store.exists { return nil }
        return gridGeneration
    }

    /// Records how the save of `generation`, the writer's `serial`th write, went; true when it
    /// worked or no longer matters.
    func finishSave(_ generation: Int, serial: Int, grid saved: Grid,
                            result: LayoutWriter.WriteResult, reportingFailure: Bool) -> Bool {
        // An older completion cannot restore an obsolete backup warning or clear a newer
        // save failure after the writer has already reported a later write.
        guard serial >= lastFinishedWriteSerial else { return true }
        lastFinishedWriteSerial = serial
        // A later save, made at once when quitting, already wrote a newer grid.
        if generation &- savedGeneration < 0 { return true }
        if let error = result.error {
            // A write of this grid or a newer one is queued after it (hiding while a save was
            // under way queues the same grid twice): that one tells how saving went. Or an
            // earlier write already saved this very grid, so the file is up to date.
            if serial != lastWriteSerial || (generation == savedGeneration && store.exists) {
                NSLog("LaunchGrid: a save failed but another covers it: \(error)")
                return true
            }
            NSLog("LaunchGrid: save failed: \(error)")
            lastSaveError = error
            let detail = String(localized: "Changes are kept while LaunchGrid runs, but may be lost when it quits.\n\n\(error.localizedDescription)")
            lastSaveFailureDetail = detail
            if reportingFailure { reportSaveFailure(detail) }
            return false
        }
        savedGeneration = generation
        if !saved.allApps.isEmpty { hasGridFile = true }
        saveFailureReported = false
        if result.backupRefreshed {
            lastBackupFailureDetail = nil
            backupFailureReported = false
        } else if let error = result.backupError {
            NSLog("LaunchGrid: layout saved but backup refresh failed: \(error)")
            lastBackupFailureDetail = String(localized: "Your layout was saved, but its previous-save backup could not be updated. Check the data folder and available disk space.\n\n\(error.localizedDescription)")
            if reportingFailure { reportLastBackupFailure() }
        }
        // Before the first layout nothing is on the grid yet, so nothing is unused either.
        if hasGridFile { onAppPathsInUse(pathsInUse) }
        return true
    }

    /// Shows the layout file in Finder. Before the first layout (or after an unreadable one was
    /// set aside) there is no file to select: the folder itself opens.
    func showDataFolder() {
        if store.exists {
            NSWorkspace.shared.activateFileViewerSelecting([store.url])
        } else {
            let folder = store.url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
    }

    /// Tells the person about the last failed save, if it failed; for a save made with
    /// `reportingFailure: false` while the overlay was still on screen.
    func reportLastSaveFailure() {
        if let detail = lastSaveFailureDetail { reportSaveFailure(detail) }
    }

    /// Called after a hidden save's fade, or before quitting, when a backup warning waited.
    /// `logOnly` writes it to the log instead: a quit by a signal (a script quitting the app)
    /// mustn't wait on an alert when the layout itself was saved.
    func reportLastBackupFailure(forceAlert: Bool = false, logOnly: Bool = false) {
        guard let detail = lastBackupFailureDetail, !backupFailureReported else { return }
        backupFailureReported = true
        if logOnly {
            NSLog("LaunchGrid: %@", detail)
        } else if isShown && !forceAlert {
            showToast(String(localized: "Layout saved, but its backup could not be updated"))
        } else {
            onError(String(localized: "Layout backup could not be updated"), detail)
        }
    }

    /// Paths of the apps on the grid, in its undo and redo history, recently pruned (which
    /// can still return to their slot), and where apps moved to mid-drag, which the grid
    /// follows at the drop but whose bookmarks have moved already.
    var appPathsInUse: Set<String> {
        let now = Date()
        var paths = Set(movesAfterDrag.flatMap(\.values))
        for g in [grid] + historyGrids {
            paths.formUnion(g.allApps.map(\.path))
            let recent = g.recentlyPruned.filter { Reconciler.isRecent($0.prunedAt, now: now) }
            paths.formUnion(recent.map(\.app.path))
        }
        return paths
    }

    /// `appPathsInUse`, and the files actions open, the apps they open them with and their
    /// pictures, in the undo and redo history too: what the sandbox must keep access to.
    var pathsInUse: Set<String> { appPathsInUse.union(actionPathsInUse) }

    /// The files actions open, the apps they open them with and their pictures, in the undo
    /// and redo history too, and those picked in the open action editor but not saved yet.
    /// Unlike the grid's apps, these keep a folder's bookmark when they are inside it: a scan
    /// folder full of grid apps can still be removed.
    var actionPathsInUse: Set<String> {
        var paths = actionEditor?.pickedPaths ?? []
        for g in [grid] + historyGrids {
            for action in g.allActions {
                if case .openFile(let path, let appPath) = action.kind {
                    paths.insert(path)
                    if let appPath { paths.insert(appPath) }
                }
                if case .image(let path) = action.icon { paths.insert(path) }
            }
        }
        return paths
    }

    func reportSaveFailure(_ detail: String) {
        // An alert would open behind the full-screen overlay and block it.
        if isShown { showToast(String(localized: "Could not save your layout")); return }
        guard !saveFailureReported else { return }
        saveFailureReported = true
        (onSaveFailure ?? onError)(String(localized: "Could not save your layout"), detail)
    }
}
