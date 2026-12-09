import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Catalog

    /// Rescans the application folders off the main thread, then reconciles. A request while
    /// a scan is under way queues one more, and `completion` runs after that one.
    func rescan(completion: (@MainActor () -> Void)? = nil) {
        if scanning {
            rescanQueued = true
            // Behind a scan already overdue, it would wait as long: go ahead with the apps known.
            if scanOverdue { completion?() } else if let completion { queuedCompletions.append(completion) }
            return
        }
        scanning = true
        scanGeneration &+= 1
        let generation = scanGeneration
        let roots = prefs.scanRoots
        let scanner = scanner
        // Apps from elsewhere are checked in the same pass, so reconciling needs no disk access.
        let candidates = outsideCandidates(includingHistory: true)
        // Bookmarks of apps added with Browse, resolved again here for those found gone.
        let inUse = FileAccess.bookmarksInUse
        Task {
            let started = Date()
            let (result, outside, disk, reopened) = await Disk.run(on: .global(qos: .utility)) {
                let result = scanner(roots)
                // Check alternate capitalization too: only the disk can tell a renamed
                // app from a missing, separate copy on a case-sensitive volume.
                let scanned = Set(result.apps.map(\.path))
                let outside = Self.readOutsideApps(candidates.filter { !scanned.contains($0) && result.aliases[$0] == nil })
                let gone = outside.checked.subtracting(outside.existing)
                let reopened = inUse.map { inUse in inUse.bookmarks.filter { gone.contains($0.key) }.compactMapValues(inUse.open) }
                return (result, outside, DiskState.read(roots: roots.map(\.path), unlisted: result.unlisted), reopened)
            }
            NSLog("LaunchGrid: scanned \(result.apps.count) apps in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            // Its waiters went ahead already when it was overdue.
            let served = self.scanOverdue
            self.scanOverdue = false
            if !result.unlisted.isEmpty {
                NSLog("LaunchGrid: could not list \(result.unlisted.joined(separator: ", ")); keeping their apps")
            }
            self.scanning = false
            self.catalogScanned(result.apps, outside: outside, unlisted: result.unlisted, aliases: result.aliases, disk: disk,
                                reopened: reopened, hasReadableRoot: result.hasReadableRoot)
            if !served { completion?() }
            if self.rescanQueued {
                self.rescanQueued = false
                let waiting = self.queuedCompletions
                self.queuedCompletions = []
                self.rescan { for done in waiting { done() } }
            }
        }
        // A read that doesn't return (a volume that stopped answering) would hold up what
        // waits for the scan: the welcome window, a file opened at launch. After a while they go
        // ahead with the apps known so far. The scan keeps its place, so no other piles up behind
        // the same stalled read; if it ends, it's taken in and the queued one follows.
        let timeout = scanTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, self.scanning, self.scanGeneration == generation, !self.scanOverdue else { return }
            NSLog("LaunchGrid: a scan has taken over \(timeout); going ahead without it")
            self.scanOverdue = true
            let waiting = [completion].compactMap { $0 } + self.queuedCompletions
            self.queuedCompletions = []
            for done in waiting { done() }
        }
    }

    /// Takes in a finished scan. `outside` holds what was read of the grid's apps outside the
    /// scan folders; any not covered are read in the background when reconciling. `unlisted` holds the folders
    /// the scan couldn't list, and `aliases` the real paths of apps it found through a symlink.
    /// `outside` and `disk` are what the scan saw of the disk, read now when not given, and
    /// `reopened` the bookmarks of apps found gone, resolved again with them.
    func catalogScanned(_ apps: [InstalledApp], outside: OutsideRead? = nil,
                        unlisted: [String] = [], aliases: [String: String] = [:], disk: DiskState? = nil,
                        reopened: [String: FileAccess.Opened]? = nil, hasReadableRoot: Bool = false) {
        outsideReadGeneration &+= 1
        let apps = apps.filter { !isSelf($0.bundleID) }
        installed = apps
        lastScanHadReadableRoot = hasReadableRoot
        installedByPath = Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        installedFoldedPaths = Set(apps.map { $0.path.lowercased() })
        pathAliases = aliases
        // Until a deferred scan reaches the grid, its new paths still count as possible
        // moves. A second scan during the same drag must not turn them into older copies.
        if drag.active, installedBeforeDrag == nil { installedBeforeDrag = everInstalled }
        installedBefore = installedBeforeDrag ?? everInstalled
        everInstalled.formUnion(apps.map(\.path))
        let outside = outside ?? Self.readOutsideApps(outsideCandidates(includingHistory: true).filter { needsDiskCheck($0) })
        outsideApps = outside.apps
        outsideChecked = outside.checked
        outsideExisting = outside.existing
        // Apps added with Browse that moved since they were read: their bookmarks know where
        // to, so they are followed before reconciling would prune them as gone.
        let absent = outside.checked.subtracting(outside.existing)
        followMovedApps(FileAccess.followVanished(absent, prefs: prefs, reopened: reopened))
        // Reopening a bookmark can restore access to the same path after the disk read
        // above said it was absent. Read that path again with the new access before pruning.
        let regained = Set(absent.filter { FileAccess.isGranted($0) })
        outsideChecked.subtract(regained)
        let disk = disk ?? DiskState.read(roots: prefs.scanRoots.map(\.path), unlisted: unlisted)
        if self.disk != disk { self.disk = disk }
        if unlistedFolders != unlisted { unlistedFolders = unlisted }
        let scanned = Self.pathsToRemember(scanned: apps.map(\.path), previous: prefs.scannedPaths,
                                           unseen: disk.missingRoots + unlisted, hasReadableRoot: hasReadableRoot)
        if prefs.scannedPaths != scanned { prefs.scannedPaths = scanned }
        if !hasScanned { hasScanned = true }
        if let style = buildAfterScan {
            buildAfterScan = nil
            if !hasGridFile { build(style: style, fitToDisplay: true) } else { reconcile() }
        } else if hasGridFile {
            reconcile()
        }
        refreshUpdatedIcons()
    }

    /// The app paths the next launch starts from as installed before. Apps in folders this scan
    /// missed or couldn't list weren't seen but aren't gone, so their earlier entries are kept;
    /// a scan that read no folder keeps them all. Otherwise they'd look newly installed next
    /// launch and could be taken for a moved copy of a deleted app.
    nonisolated static func pathsToRemember(scanned: [String], previous: [String], unseen: [String],
                                            hasReadableRoot: Bool) -> [String] {
        let folders = unseen.map { ($0.hasSuffix("/") ? $0 : $0 + "/").lowercased() }
        let kept = previous.filter { path in
            !hasReadableRoot || folders.contains { path.lowercased().hasPrefix($0) }
        }
        return Array(Set(scanned).union(kept)).sorted()
    }

    /// Paths of grid apps, recently pruned ones, and path-based exclusions. Exclusions
    /// need disk checks too before following a change in capitalization.
    func outsideCandidates(includingHistory: Bool = false) -> [String] {
        let grids = includingHistory ? [grid] + historyGrids : [grid]
        let recent = grids.flatMap(\.recentlyPruned).filter { Reconciler.isRecent($0.prunedAt, now: Date()) }
        var seen = Set<String>()
        let paths = (grids.flatMap(\.allApps) + recent.map(\.app)).filter { !isSelf($0.bundleID) }.map(\.path)
            + grid.removedBundleIDs.filter { $0.hasPrefix("/") }.sorted()
        return paths.filter { seen.insert($0).inserted }
    }

    /// What was read of apps outside the scan folders.
    struct OutsideRead: Sendable {
        /// The apps found, by path.
        var apps: [String: InstalledApp] = [:]
        /// Every path looked at.
        var checked: Set<String> = []
        /// The paths with something on disk, readable as an app or not.
        var existing: Set<String> = []
    }

    /// Reads the apps at `paths`; those missing or unreadable are left out of `apps`.
    nonisolated static func readOutsideApps(_ paths: [String]) -> OutsideRead {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        let apps = existing.compactMap { AppScanner.read(appAt: URL(fileURLWithPath: $0)) }
        return OutsideRead(apps: Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }),
                           checked: Set(paths), existing: Set(existing))
    }

    /// Whether something was on disk at `path` when it was last read: a scanned app, or one
    /// outside the scan folders. No disk access, so reconciling can't hang on a stalled volume.
    var knownToExist: (String) -> Bool {
        let scanned = installedByPath, outside = outsideApps, existing = outsideExisting
        return { scanned[$0] != nil || outside[$0] != nil || existing.contains($0) }
    }

    /// Drops icons of apps updated in place since they were rendered, then reloads them.
    func refreshUpdatedIcons() {
        let paths = grid.allApps.map(\.path)
        Task {
            let stale = await Disk.run(on: .global(qos: .utility)) { IconProvider.shared.dropStale(paths) }
            guard !stale.isEmpty else { return }
            // Re-render before bumping the generation, so views reload the new icons, not a miss.
            await IconProvider.shared.renderAll(stale)
            self.iconGeneration += 1
        }
    }

    /// "Regenerate Icons": re-renders every icon; `completion` runs once they are all back in the
    /// cache. Views reload them only then, so none shows a placeholder meanwhile.
    func regenerateIcons(completion: (@MainActor () -> Void)? = nil) {
        let paths = grid.allApps.map(\.path)
        Task {
            await IconProvider.shared.regenerate(paths)
            iconGeneration += 1
            completion?()
        }
    }

    /// Whether a scan could have seen an app at `path`. Absence says nothing about apps on
    /// an unmounted volume or under a scan folder that is currently missing or couldn't be listed.
    /// `mountedVolumes`, the names in /Volumes, comes from the last scan when given.
    nonisolated static func isReachable(_ path: String, unreachableFolders: [String], mountedVolumes: Set<String>? = nil) -> Bool {
        if unreachableFolders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
        return Volume.unmountedVolume(for: path, mounted: mountedVolumes) == nil
    }

    /// Whether a scan could have seen an app at `path`, as of the last scan. A saved app
    /// bookmark without active access leaves its existence unknown too. Never looks at the
    /// disk: when the mounted volumes couldn't be told, apps on any of them keep their tiles.
    var isReachable: (String) -> Bool {
        let unreachable = unreachableFolders, mounted = disk.mountedVolumes ?? []
        let unresolved = FileAccess.unresolvedAppPaths
        return { !unresolved.contains($0) && Self.isReachable($0, unreachableFolders: unreachable, mountedVolumes: mounted) }
    }

    /// Folders that are there but the last scan couldn't list (privacy controls, a stalled
    /// volume, a lapsed sandbox bookmark), for Settings; a missing scan folder isn't one.
    var unreadableFolders: [String] {
        let unreadable = Set(disk.unreadable)
        return unlistedFolders.filter(unreadable.contains)
    }

    /// Scan folders that were missing at the last scan, for Settings.
    var missingFolders: [String] { disk.missingRoots }

    /// Scan folders missing at the last scan, and folders it couldn't list.
    var unreachableFolders: [String] {
        disk.missingRoots + unlistedFolders
    }

    /// Merges the catalog into the grid. Not an undo step: it mirrors the disk.
    func reconcile() {
        guard !installed.isEmpty || lastScanHadReadableRoot else { return }
        // A drag's gap and targets are slots among the items on screen: changing them under
        // it would drop in the wrong place, or lose the item dragged. Wait for the drop.
        if drag.active {
            reconcileAfterDrag = true
            return
        }
        // Apps added from outside the scanned folders stay as long as they exist on disk,
        // and recently pruned ones there can still return to their slot. The scan read them;
        // only ones that reached the grid since are read here.
        let candidates = outsideCandidates().filter { needsDiskCheck($0) }
        // Ones that reached the grid since (an undo, an app added with Browse) are read off the
        // main thread; until then they count as out of reach, so they keep their tiles.
        let unchecked = Set(candidates.filter { !outsideChecked.contains($0) })
        readOutsideAppsInBackground(unchecked.subtracting(outsideReading))
        // Alternate capitalization is checked for existence, but must not introduce a
        // second installed copy alongside the scan's spelling.
        let extra = candidates.filter { isOutside($0) }.compactMap { outsideApps[$0] }
        let reachable = isReachable
        // Removed apps can move while only history remembers their identity. Discover
        // those moves before auto-add, so a renamed copy keeps its path-based exclusion.
        let checked = outsideChecked
        let historyMoves = scannedMovesInHistory(installed: installed + extra,
            isReachable: { reachable($0) && (!self.needsDiskCheck($0) || checked.contains($0)) },
            pathExists: knownToExist)
        var g = grid
        g.followMoves(historyMoves)
        let report = Reconciler.reconcile(&g, installed: installed + extra, autoAdd: prefs.autoAddApps,
                                          pruneOnEmpty: lastScanHadReadableRoot,
                                          isReachable: { !unchecked.contains($0) && reachable($0) },
                                          pathExists: knownToExist, aliases: pathAliases,
                                          wasInstalledBefore: installedBefore.contains)
        let old = grid
        // A scan can discover a move or rename without a sandbox bookmark. Carry its
        // confirmed paths into history too, including exclusions in a pending redo.
        let previousPaths = Dictionary((old.allApps + old.recentlyPruned.map(\.app)).map { ($0.id, $0.path) },
                                       uniquingKeysWith: { first, _ in first })
        let moves = Dictionary(g.allApps.compactMap { app -> (String, String)? in
            guard let previous = previousPaths[app.id], previous != app.path else { return nil }
            return (previous, app.path)
        }, uniquingKeysWith: { first, _ in first }).merging(historyMoves) { confirmed, _ in confirmed }
        followMovesInHistory(moves)
        guard g != grid else { return }
        if !report.isEmpty {
            NSLog("LaunchGrid: reconcile added \(report.added), removed \(report.removed), moved \(report.moved), restored \(report.restored)")
        }
        grid = g
        afterChange(from: old)
        noteNewApps(added: report.added, before: old)
        if !report.added.isEmpty || !report.restored.isEmpty {
            IconProvider.shared.prewarm(g.allApps.map(\.path))
        }
    }

    /// Apps auto-add just put on the grid get the new-app dot (not ones returning, nor
    /// ones moved or renamed); paths no longer on the grid lose theirs.
    func noteNewApps(added: [String], before old: Grid) {
        var paths = prefs.newAppPaths
        if !added.isEmpty {
            let names = Set(added)
            let known = Set(old.allApps.map(\.path) + old.recentlyPruned.map(\.app.path))
            let ids = Set(old.allApps.map(\.id))
            for app in grid.allApps where names.contains(app.name) && !known.contains(app.path) && !ids.contains(app.id) {
                paths.insert(app.path)
            }
        }
        let onGrid = Set(grid.allApps.map(\.path))
        paths = paths.filter(onGrid.contains)
        if paths != prefs.newAppPaths { prefs.newAppPaths = paths }
    }

    /// Whether `app` was auto-added and hasn't been opened yet.
    func isNew(_ app: AppRef) -> Bool { prefs.newAppPaths.contains(app.path) }

    func readOutsideAppsInBackground(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        outsideReading.formUnion(paths)
        let reader = outsideReader
        let generation = outsideReadGeneration
        Task {
            let read = await Disk.run { reader(Array(paths)) }
            outsideReading.subtract(paths)
            if generation == outsideReadGeneration {
                outsideApps.merge(read.apps) { _, new in new }
                outsideChecked.formUnion(read.checked)
                outsideExisting.formUnion(read.existing)
            }
            // A newer scan may not cover apps added since it started. Reconcile even when
            // discarding this read, so those paths are checked again instead of kept forever.
            if hasGridFile { reconcile() }
        }
    }

    /// Whether the scan leaves this exact path's existence unanswered.
    func needsDiskCheck(_ path: String) -> Bool {
        installedByPath[path] == nil && pathAliases[path] == nil
    }

    /// Whether `path` could add a copy beyond the scan's paths and alternate spellings.
    func isOutside(_ path: String) -> Bool {
        needsDiskCheck(path) && !installedFoldedPaths.contains(path.lowercased())
    }

    func isSelf(_ bundleID: String?) -> Bool {
        bundleID != nil && bundleID == ownBundleID
    }

    var missingApps: [InstalledApp] {
        // As when reconciling, only a path known to be gone can stand for a moved copy.
        // Use the background reads; inspecting a stalled volume here would block the menu.
        let exists = knownToExist, checked = outsideChecked
        return Reconciler.missingApps(in: grid, installed: installed, isReachable: isReachable,
                                     pathExists: { !checked.contains($0) || exists($0) },
                                     wasInstalledBefore: installedBefore.contains)
    }

    /// Installed apps kept off the grid by an exclusion. Not the size of `removedBundleIDs`,
    /// which also remembers apps deleted since, and may hold a bundle ID and a path for one app.
    var excludedApps: [InstalledApp] {
        let onGrid = Set(grid.allApps.map(\.path))
        return installed.filter { grid.isExcluded($0) && !onGrid.contains($0.path) }
    }

    func addApps(_ apps: [InstalledApp]) {
        // Before the first layout, one app saved alone would count as the layout: only include
        // them in the build to come.
        guard hasGridFile else { return chooseApps(include: apps, exclude: []) }
        let installed = self.installed
        let aliases = pathAliases
        let before = grid.allApps.count
        apply { Reconciler.add(apps, to: &$0, installed: installed, aliases: aliases) }
        // Picked with Browse, an app can already be on the grid: say so rather than "Added".
        let added = grid.allApps.count - before
        if added == 0 {
            showToast(apps.count == 1 ? String(localized: "\(apps[0].name) is already on the grid") : String(localized: "These apps are already on the grid"))
        } else {
            showToast(added == 1 && apps.count == 1 ? String(localized: "Added \(apps[0].name)") : String(localized: "Added \(added) apps"))
        }
    }

    func installedApp(for ref: AppRef) -> InstalledApp? {
        installedByPath[ref.path]
    }

    /// Lays out every installed app the user hasn't excluded, and those on the grid from
    /// outside the scan folders (added with Browse), keeping the exclusions. `fitToDisplay`
    /// (the first layout, from the welcome window) sizes the grid for the display instead of
    /// keeping its size.
    /// Lays out every included app from scratch. By colour, the icons are drawn first, as
    /// their colour is read from the drawing: `done` follows the build, at once otherwise.
    func build(style: BuildStyle, fitToDisplay: Bool = false, done: @escaping () -> Void = {}) {
        var seen = Set<String>()
        let apps = (installed + outsideGridApps).filter { !grid.isExcluded($0) && seen.insert($0.path).inserted }
        let size: (rows: Int, columns: Int) = fitToDisplay ? suggestedGridSize : (grid.rows, grid.columns)
        let finish = { [self] in
            var new = GridBuilder.build(from: apps, style: style, rows: size.rows, columns: size.columns,
                                        hue: style == .byColour ? { $0.colourHue } : nil)
            new.removedBundleIDs = grid.removedBundleIDs
            replaceGrid(new, keepingActions: true)
            done()
        }
        guard style == .byColour else { return finish() }
        Task { @MainActor in
            await IconProvider.shared.renderAll(apps.map(\.path).filter { IconProvider.shared.cached($0) == nil })
            finish()
        }
    }

    /// Builds now, or once the first scan has found the installed apps.
    func buildWhenScanned(style: BuildStyle) {
        if hasScanned { build(style: style, fitToDisplay: !hasGridFile) } else { buildAfterScan = style }
    }

    // MARK: Choosing apps

    /// The grid's apps from outside the scan folders, as last read from disk (with their
    /// category), or as the grid knows them when not read yet.
    var outsideGridApps: [InstalledApp] {
        grid.allApps.filter { isOutside($0.path) }
            .map { outsideApps[$0.path] ?? InstalledApp(bundleID: $0.bundleID, path: $0.path, name: $0.name) }
    }

    /// Apps the user can include or exclude: the installed ones plus any added from elsewhere.
    /// One entry per copy, so Xcode and Xcode-beta are chosen separately.
    var selectableApps: [InstalledApp] {
        var seen = Set<String>()
        return (installed + outsideGridApps)
            .filter { seen.insert($0.path).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Paths of the included apps. Before the first layout that's every app not excluded,
    /// since the build lays them all out; after it, the apps on the grid.
    var includedPaths: Set<String> {
        hasGridFile ? Set(grid.allApps.map(\.path)) : Set(selectableApps.filter { !grid.isExcluded($0) }.map(\.path))
    }

    /// Applies changes from the app chooser. Before the first layout it only records them,
    /// for the build or import that follows.
    func chooseApps(include: [InstalledApp], exclude: [InstalledApp]) {
        guard !include.isEmpty || !exclude.isEmpty else { return }
        let among = selectableApps
        guard hasGridFile else {
            var g = grid
            g.setExcluded(include: include, exclude: exclude, among: among)
            grid = g
            return
        }
        // A tile whose app is gone from a reachable place is the old place of an installed copy.
        // From what the last reads saw, without touching the disk: a path not read yet isn't stale.
        let isReachable = isReachable, exists = knownToExist, checked = outsideChecked
        let isStale: (String) -> Bool = { checked.contains($0) && isReachable($0) && !exists($0) }
        apply { Reconciler.choose(include: include, exclude: exclude, in: &$0, installed: among, isStale: isStale) }
        IconProvider.shared.prewarm(include.map(\.path))
        let toast = switch (include.isEmpty, exclude.isEmpty) {
        case (false, true): String(localized: "\(include.count) included — ⌘Z to undo")
        case (true, false): String(localized: "\(exclude.count) excluded — ⌘Z to undo")
        default: String(localized: "\(include.count) included, \(exclude.count) excluded — ⌘Z to undo")
        }
        showToast(toast, undoable: true)
    }
}
