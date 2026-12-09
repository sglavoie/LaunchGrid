import AppKit
import LaunchGridCore

/// What reading the saved layout at launch found, for `AppState.init` to take over.
struct SavedLayout {
    var grid: Grid?
    var skipped = 0
    var loadProblem: (message: String, backup: URL)?
    var recoveryNotice: (title: String, message: String, file: URL)?
    var savesBlocked = false
}

extension AppState {
    /// Reads the saved layout at launch. One that can't be read is set aside (or replaced by the
    /// previous save), and `loadProblem`, `recoveryNotice` or `savesBlocked` say what happened.
    static func loadSavedLayout(from store: GridStore) -> SavedLayout {
        var result = SavedLayout()
        guard store.exists else { return result }
        do {
            (result.grid, result.skipped) = try store.loadCountingSkipped()
        } catch {
            // Keep the file for inspection (or for the newer version) and start fresh.
            let newer = if case GridFileError.unsupportedVersion = error { true } else { false }
            // The file a symlink points at, set aside beside its backup: moving the link
            // would lose both, and the next save would write a file over the link.
            let file = store.fileURL
            let backup = recoveryFileURL(for: file, kind: newer ? "newer" : "corrupt")
            do {
                try FileManager.default.moveItem(at: file, to: backup)
                NSLog("LaunchGrid: could not load grid (\(error)); moved to \(backup.path)")
                if !newer, let previous = try? store.loadBackup() {
                    // An earlier save: at most about `backupInterval` behind.
                    NSLog("LaunchGrid: restored the previous save from \(store.backupURL.path)")
                    result.grid = previous
                    result.recoveryNotice = (
                        String(localized: "Your layout was restored from the previous save"),
                        String(localized: "Your saved layout could not be read, so LaunchGrid restored an earlier save. Changes from the last few minutes may be missing; the unreadable file was kept as \(backup.lastPathComponent)."),
                        backup)
                } else {
                    // The next saves replace the backup with the new layout: set the one that
                    // couldn't be read fully aside too, under a name rotation leaves alone.
                    var keptBackup: URL?
                    if !newer && FileManager.default.fileExists(atPath: store.backupURL.path) {
                        let aside = recoveryFileURL(for: file, kind: "partial-backup")
                        do {
                            try FileManager.default.moveItem(at: store.backupURL, to: aside)
                            keptBackup = aside
                        } catch {
                            NSLog("LaunchGrid: could not set the unreadable backup aside (\(error))")
                        }
                    }
                    let message = newer
                        ? String(localized: "Your saved layout was made by a newer version of LaunchGrid. It was kept as \(backup.lastPathComponent).")
                        : keptBackup.map { String(localized: "Your saved layout could not be read and was kept as \(backup.lastPathComponent). Its previous-save backup also could not be read completely and was kept as \($0.lastPathComponent).") }
                            ?? String(localized: "Your saved layout could not be read, so it was set aside as \(backup.lastPathComponent).")
                    result.loadProblem = (message, backup)
                }
            } catch let moveError {
                // It stays where it is, the only copy: don't save over it until it's gone.
                NSLog("LaunchGrid: could not load grid (\(error)) nor move it aside (\(moveError)); not saving over it")
                result.savesBlocked = true
                let name = store.url.lastPathComponent
                let message = newer
                    ? String(localized: "Your saved layout was made by a newer version of LaunchGrid and couldn't be set aside, so LaunchGrid won't save over it. Move \(name) elsewhere and your changes will be saved.")
                    : String(localized: "Your saved layout could not be read and couldn't be set aside, so LaunchGrid won't save over it. Move \(name) elsewhere and your changes will be saved.")
                result.loadProblem = (message, store.url)
            }
        }
        return result
    }

    /// The layout read at launch, with the setup marker set when it already has a layout.
    static func markingLayout(_ loaded: Grid?) -> (grid: Grid?, hasLayout: Bool) {
        var layout = loaded
        // Older files have no setup marker. Apps or restoration records still identify
        // their existing layout, and the next edit saves the marker even if it empties it.
        // Actions alone don't: they came after the marker, so a file holding them without it
        // was saved before the first layout (New Action… from the welcome window's menu bar).
        let hasLayout = layout.map { $0.hasCreatedLayout || !$0.allApps.isEmpty || !$0.recentlyPruned.isEmpty } ?? false
        if hasLayout { layout?.hasCreatedLayout = true }
        return (layout, hasLayout)
    }

    /// The first-run and recovery follow-ups once the layout read at launch is the grid.
    func finishLoading(hasLayout: Bool, skipped: Int) {
        if hasLayout && !prefs.firstsSeen.contains(Self.firstsChecked) { noteFirstsAlreadyHad() }
        if skipped > 0 { keepPartlyReadFile(skipped: skipped) }
        // The unreadable file is gone: write the restored layout back before anything else
        // can go wrong, or the next launch would find no layout at all.
        if recoveryNotice != nil && !savesBlocked { scheduleSave() }
    }
}
