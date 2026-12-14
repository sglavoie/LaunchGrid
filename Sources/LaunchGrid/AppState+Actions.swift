import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Actions

    @discardableResult
    func launch(_ app: AppRef) -> Task<Void, Never>? {
        launch([app], from: app.id)
    }

    /// Opens every app in the folder `id`, on all its pages, in its order; its actions are
    /// left alone. Nil when it holds no app.
    @discardableResult
    func launchAllApps(inFolder id: UUID) -> Task<Void, Never>? {
        grid.folder(id).flatMap { launch($0.apps, from: id) }
    }

    /// Opens `apps` as one gesture from the tile `tileID` (the app's own, or a folder's): the
    /// grid zooms, hides or pulses once, and only the first app comes forward. The task ends
    /// once every app has opened or failed; nil when none of them is on the grid.
    @discardableResult
    func launch(_ apps: [AppRef], from tileID: UUID) -> Task<Void, Never>? {
        // A SwiftUI tile or an open menu can still hold a ref from before a scan moved it.
        var seen = Set<String>()
        let apps = apps.compactMap { grid.item($0.id)?.app }.filter { seen.insert($0.path).inserted }
        guard let first = apps.first else { return nil }
        for app in apps {
            recordUse(.app(app))
            if isNew(app) { prefs.newAppPaths.remove(app.path) }
        }
        // Get out of the way at once, as Launchpad does; a slow app can take seconds. Staying
        // up, the grid opens it behind itself and keeps the keyboard, to open more.
        let hides = prefs.hideAfterLaunch
        // A copy on an external volume counts as intentional if it was scanned or added
        // to the layout. An unknown copy may be on a mounted installer disk image.
        let knownPaths = Set(installed.map(\.path) + grid.allApps.map(\.path))
        let excludedPaths = Set(grid.removedBundleIDs.filter { $0.hasPrefix("/") })
        if hides && apps.count == 1 { prepareFlight(for: first) }
        showOpening(tileID, hides: hides)
        if hides { onHideForLaunch() } else { apps.forEach { showLaunching($0.id) } }
        // All at once; only the first activates, so the focus doesn't pass from app to app.
        let opens = apps.map { app in
            let otherTilePaths = Set(grid.allApps.filter { $0.id != app.id && $0.bundleID == app.bundleID }.map(\.path))
            return Task { try await openApp(app, hides && app.id == first.id, knownPaths, excludedPaths, otherTilePaths) }
        }
        return Task {
            var failures: [(app: AppRef, error: Error)] = []
            var behind: NSRunningApplication?
            for (app, open) in zip(apps, opens) {
                do {
                    let (path, running) = try await open.value
                    if !hides {
                        // The first opened comes forward when the grid hides.
                        if behind == nil { behind = running; onLaunchedBehind(running) }
                        Task { await self.waitForLaunch(of: app.id, running) }
                    }
                    // Off the main thread: a stalled volume mustn't hang the app.
                    let gone = path == app.path ? false
                        : await Disk.run { !FileManager.default.fileExists(atPath: app.path) }
                    if Self.followsLaunch(to: path, of: app, in: grid, isReachable: isReachable, pathExists: { _ in !gone }) {
                        rememberPath(path, of: app.id)
                    }
                } catch {
                    endLaunching(app.id)
                    // Cancelled by the person, e.g. at Gatekeeper's prompt: they know.
                    if !Launcher.isUserCancel(error) { failures.append((app, error)) }
                }
            }
            reportLaunchFailures(failures)
        }
    }

    /// One message for the apps of a launch that didn't open; the others opened regardless.
    func reportLaunchFailures(_ failures: [(app: AppRef, error: Error)]) {
        guard let failure = failures.first else { return }
        // Gone: one outside the scan folders (added with Browse) has no watcher to tell,
        // and would stay until the next periodic scan. Look again now.
        if failures.contains(where: { $0.error is Launcher.NotFound }) { rescan() }
        if failures.count == 1 {
            let (app, error) = failure
            if isShown {
                showToast(String(localized: "Could not open \(app.title): \(error.localizedDescription)"))
            } else {
                onError(String(localized: "Could not open \(app.title)"), error.localizedDescription)
            }
            return
        }
        let names = ListFormatter.localizedString(byJoining: failures.map(\.app.title))
        if isShown {
            showToast(String(localized: "Could not open \(names)"))
        } else {
            onError(String(localized: "Could not open \(names)"),
                    failures.map { String(localized: "\($0.app.title): \($0.error.localizedDescription)") }.joined(separator: "\n"))
        }
    }

    /// How long a launch ring turns at most, from the click: as long as the Dock bounces an
    /// app. One that never says it has finished (not built on AppKit), or that waits at a
    /// dialog of its own, isn't followed further.
    static let launchRingLimit: Duration = .seconds(10)

    func showLaunching(_ id: UUID) {
        let start = Date()
        launchStarts[id] = start
        launchingApps.insert(id)
        Task {
            try? await Task.sleep(for: Self.launchRingLimit)
            endLaunching(id, startedAt: start)
        }
    }

    func endLaunching(_ id: UUID, startedAt start: Date? = nil) {
        guard start == nil || launchStarts[id] == start else { return }
        launchStarts[id] = nil
        launchingApps.remove(id)
    }

    /// Keeps the launch ring on `id` until its app has finished launching (or the time limit).
    func waitForLaunch(of id: UUID, _ running: NSRunningApplication) async {
        let start = launchStarts[id]
        while !running.isFinishedLaunching, !running.isTerminated, launchStarts[id] == start, start != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        endLaunching(id, startedAt: start)
    }

    /// The running copies `app` stands for, as `isRunning` judges them: the same copy, or any
    /// copy of its app when only one tile has it.
    func runningInstances(of app: AppRef) -> [NSRunningApplication] {
        let shared = (app.bundleID.map { id in grid.allApps.filter { $0.bundleID == id }.count } ?? 0) > 1
        return NSWorkspace.shared.runningApplications.filter { running in
            guard running.activationPolicy == .regular, running.processIdentifier != getpid() else { return false }
            if running.bundleURL?.path == app.path { return true }
            return !shared && app.bundleID != nil && running.bundleIdentifier == app.bundleID
        }
    }

    enum RunningCommand { case hide, quit, forceQuit }

    /// Hides or quits the running app `app` stands for, from its menu or ⌘⌫. An app that asks
    /// to save its documents first does so in front of the grid's place: it hides for that.
    func command(_ command: RunningCommand, _ app: AppRef) {
        let instances = runningInstances(of: app)
        guard !instances.isEmpty else { return }
        // The app quit or hidden may be the one in front: macOS then brings the next one
        // forward, which mustn't take the grid away.
        onKeepThroughFocusChange()
        for running in instances {
            switch command {
            case .hide: running.hide()
            case .quit: running.terminate()
            case .forceQuit: running.forceTerminate()
            }
        }
        switch command {
        case .hide: showToast(String(localized: "Hid \(app.title)"))
        case .quit: showToast(String(localized: "Quitting \(app.title)"))
        case .forceQuit: showToast(String(localized: "Force quit \(app.title)"))
        }
        // Quitting can bring up a "save changes?" sheet, which waits behind the grid: look
        // again shortly, and get out of the way if the app is still there and has come forward.
        guard command == .quit else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if isShown, instances.contains(where: { !$0.isTerminated && $0.isActive }) { onHide() }
        }
    }

    /// Whether launching `app` through its bundle ID, which opened the copy at `launched`,
    /// means the app moved there. Not when another tile already stands for that copy,
    /// when its own path is only out of reach (an unmounted
    /// volume), or when its app is still there and merely failed to open.
    nonisolated static func followsLaunch(
        to launched: String, of app: AppRef, in grid: Grid,
        isReachable: (String) -> Bool,
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        launched != app.path && isReachable(app.path) && !pathExists(app.path)
            && !grid.allApps.contains { $0.id != app.id && $0.path == launched }
    }

    /// Records where a moved app now lives. Not an undo step: like `reconcile()`, it mirrors the disk.
    func rememberPath(_ path: String, of id: UUID) {
        guard let old = grid.item(id)?.app?.path, old != path else { return }
        // Its bookmark, if added with Browse, follows it too (and may find other moves),
        // resolved off the main thread where the system's calls go.
        let folders = prefs.extraFolders
        guard FileAccess.followsInBackground(old) else {
            followMovedApps(FileAccess.follow(old, prefs: prefs).merging([old: path]) { found, _ in found })
            return noteScanFoldersMoved(from: folders)
        }
        Task {
            let found = await FileAccess.followInBackground(old, prefs: prefs)
            followMovedApps(found.merging([old: path]) { found, _ in found })
            noteScanFoldersMoved(from: folders)
        }
    }

    /// Resolving bookmarks can follow an extra scan folder to its new place too: the watcher
    /// and the scan then move with it.
    func noteScanFoldersMoved(from folders: [String]) {
        if prefs.extraFolders != folders { onScanFoldersMoved() }
    }

    /// Follows apps that moved, old path to new (as found by their sandbox bookmarks), in the
    /// undo and redo history too: undoing must not bring back a place the app has left. Not an
    /// undo step: it mirrors the disk.
    func followMovedApps(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        // Not under a drag, which may be on the extra page past the last that a change would
        // take the view off: at the drop.
        if drag.active {
            movesAfterDrag.append(moves)
            return
        }
        followMovesInHistory(moves)
        var g = grid
        g.followMoves(moves)
        guard g != grid else { return }
        let old = grid
        grid = g
        afterChange(from: old)
    }

    func followMovesInHistory(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        // An app that moved away leaves its old path empty. One showing up there later is new
        // (the app renamed back), not a copy that was there beside it all along.
        everInstalled.subtract(moves.keys.filter { installedByPath[$0] == nil })
        for i in undoStack.indices { undoStack[i].followMoves(moves) }
        for i in redoStack.indices { redoStack[i].followMoves(moves) }
    }

    /// Finds moves of apps absent from the live layout using the same copy matching as
    /// reconciliation. Live tiles and pending restorations own their paths; history cannot
    /// redirect one of them or claim its copy. Conflicting historical identities stay put.
    func scannedMovesInHistory(installed: [InstalledApp], isReachable: (String) -> Bool,
                                       pathExists: (String) -> Bool) -> [String: String] {
        let live = grid.allApps + grid.recentlyPruned.map(\.app)
        let owned = Set(live.map(\.path)).union(live.compactMap { pathAliases[$0.path] })
        var destinations: [String: Set<String>] = [:]
        for snapshot in historyGrids {
            var refreshed = snapshot
            _ = Reconciler.reconcile(&refreshed, installed: installed, autoAdd: false, pruneMissing: false,
                                      isReachable: isReachable, pathExists: pathExists, aliases: pathAliases,
                                      wasInstalledBefore: installedBefore.contains)
            let paths = Dictionary((snapshot.allApps + snapshot.recentlyPruned.map(\.app)).map { ($0.id, $0.path) },
                                   uniquingKeysWith: { first, _ in first })
            for app in refreshed.allApps {
                guard let old = paths[app.id], old != app.path,
                      !owned.contains(old), !owned.contains(app.path) else { continue }
                destinations[old, default: []].insert(app.path)
            }
        }
        return destinations.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    /// A search result clicked (or Return) in edit mode: rather than launching it, as edit mode
    /// never launches, shows it where it is to arrange it. The search clears, the view goes to
    /// its page (its folder open, if it's in one) and keyboard focus lands on it.
    func reveal(_ app: AppRef) { reveal(.app(app)) }

    /// A search-only action has no slot to show, so nothing happens.
    func reveal(_ item: GridItem) {
        guard let loc = grid.locate(item.id) else { return }
        // Revealed in the folder the search started in, that folder's selection stays, as when
        // the search is closed: it's in sight again.
        let folderID = loc.folderIndex.map { _ in grid.pages[loc.page].items[loc.index].id }
        let kept = folderID != nil && folderID == folderBeforeSearch?.id
            ? selection.intersection(grid.folder(folderID!)?.itemIDs ?? []) : []
        query = ""
        selection.formUnion(kept)
        if let fi = loc.folderIndex {
            goToPage(loc.page)
            openFolder(grid.pages[loc.page].items[loc.index].id)
            folderPage = fi / FolderLayout.perPage(grid)
            focusIndex = fi
        } else {
            if openFolderID != nil { openFolderID = nil }
            goToPage(loc.page)
            focusIndex = loc.index
        }
    }

    /// A search result clicked or chosen with Return: launched or run, or in edit mode revealed.
    func activateResult(_ match: Search.Match) {
        if case .action(let a) = match.item, let pane = SettingsPane.pane(for: a.id) { return openPane(pane) }
        if case .action(let a) = match.item, let command = AppCommand.command(for: a.id) { return perform(command) }
        if editing { return reveal(match.item) }
        switch match.item {
        case .app(let a): launch(a)
        case .action(let a): run(a, argument: match.argument)
        case .folder(let f): openFolder(f.id)
        }
    }

    /// Runs an action, with the argument typed after its keyword in search. As launching an
    /// app: the grid gets out of the way first (when set to), and a failure is told in a toast
    /// while it's up, in an alert otherwise. A link that isn't one fails before the grid hides.
    /// Returns the work started, for the tests to wait on.
    @discardableResult
    func run(_ action: Action, argument: String?) -> Task<Void, Never>? {
        // A SwiftUI tile or an open menu can still hold an action from before it was edited.
        guard let action = grid.item(action.id)?.action else { return nil }
        // From a grid file someone opened: it runs once it has been looked at in the editor.
        if action.needsReview {
            onEditAction(action, nil)
            return nil
        }
        let plan: ActionRunner.Plan
        do {
            plan = try ActionRunner.plan(action.kind, argument: argument)
        } catch {
            reportRunFailure(of: action, error)
            return nil
        }
        if case .code(let job) = plan, job.mode == .background {
            // It stays in view while it runs: the tile's badge and a toast say how it went.
            if runningActions[action.id] != nil, !onConfirmRunAgain(action) { return nil }
            recordUse(.action(action))
            showOpening(action.id, hides: false)
            startInBackground(action, job)
            if isShown { celebrate(.action) }
            return nil
        }
        recordUse(.action(action))
        let hides = prefs.hideAfterLaunch
        // Said while the grid stays up to show it, else the next time.
        if isShown && !hides { celebrate(.action) }
        showOpening(action.id, hides: hides)
        if hides { onHideForLaunch() }
        return Task {
            do {
                var plan = plan
                // Its bookmark didn't open at launch (a volume that wasn't connected): try it
                // again now, following the file if it was moved.
                if case .openFile(let path, _) = plan, FileAccess.hasPendingBookmark(path) {
                    let folders = prefs.extraFolders
                    followMovedApps(await FileAccess.restoreInBackground(prefs: prefs))
                    noteScanFoldersMoved(from: folders)
                    if let now = grid.item(action.id)?.action, let again = try? ActionRunner.plan(now.kind, argument: argument) {
                        plan = again
                    }
                }
                let running = try await actionRunner.perform(plan, activates: hides)
                if !hides, let running { onLaunchedBehind(running) }
            } catch {
                if Launcher.isUserCancel(error) { return }
                reportRunFailure(of: action, error)
            }
        }
    }

    /// Does what a LaunchGrid command found by search says. The search stays, for Esc to
    /// come back to once the panel closes.
    func perform(_ command: AppCommand) {
        switch command {
        case .keyboardShortcuts: showingShortcuts = true
        case .springCleaning: showSpringCleaning()
        }
    }

    /// Opens a System Settings pane found by search, as a link action opens its link: the grid
    /// gets out of the way first (when set to), and it counts toward what's opened most.
    func openPane(_ pane: SettingsPane) {
        guard let url = URL(string: pane.url) else { return }
        recordUse(.action(pane.action))
        let hides = prefs.hideAfterLaunch
        showOpening(pane.uuid, hides: hides)
        if hides { onHideForLaunch() }
        NSWorkspace.shared.open(url)
    }

    /// What opening `id` looks like: hiding, its tile zooms toward you as the others recede;
    /// staying up, it pulses.
    func showOpening(_ id: UUID, hides: Bool) {
        guard isShown else { return }
        if hides {
            launchingID = id
        } else {
            launchPulse = (id, launchPulse.count &+ 1)
        }
    }

    /// Notes an open for search's ranking (`Usage`).
    func recordUse(_ item: GridItem) {
        prefs.usage.record(item)
        usageGeneration &+= 1
        noteInUse([item])
    }

    /// Starts a command or script in the background and follows it to its end.
    func startInBackground(_ action: Action, _ job: CodeJob) {
        let id = action.id
        // `onEnd` always comes in a later main-actor turn, once `start` has returned.
        let started = StartedRun()
        do {
            let run = try actionRunner.start(job) { [weak self] result in
                self?.ended(started.id, of: id, result)
            }
            started.id = run.id
            runningActions[id, default: RunHandle()].runs.append(run)
            if isShown { AccessibilityNotification.Announcement(String(localized: "Running \(action.name)")).post() }
        } catch {
            reportRunFailure(of: action, error)
        }
    }

    /// The run `startInBackground` started, for its end to find.
    final class StartedRun: @unchecked Sendable {
        var id: UUID?
    }

    func ended(_ runID: UUID?, of actionID: UUID, _ result: RunResult) {
        if var handle = runningActions[actionID] {
            handle.runs.removeAll { $0.id == runID }
            runningActions[actionID] = handle.runs.isEmpty ? nil : handle
        }
        lastRun[actionID] = result
        let name = grid.item(actionID)?.action?.name ?? String(localized: "the action")
        switch result.ending {
        case .exited(0):
            // Nothing to say once the grid is gone: it did what it was asked.
            if isShown { showToast(String(localized: "\(name) finished")) }
        case .stopped:
            if isShown { showToast(String(localized: "Stopped \(name)")) }
        default:
            if isShown {
                showToast(String(localized: "\(name) failed: \(result.summary)"))
            } else {
                onError(String(localized: "\(name) failed"), result.summary)
            }
        }
    }

    /// Stops an action's background runs (every copy).
    func stopRuns(of actionID: UUID) {
        runningActions[actionID]?.stop()
    }

    /// Stops every background run, as LaunchGrid quits: they aren't left running on their own.
    func stopAllRuns() {
        CodeRun.stopAll(runningActions.values.flatMap(\.runs) + Array(testRuns.values))
    }

    /// Why an action can't run here, said on its tile: a command in the Mac App Store build, or a
    /// script that isn't in the Application Scripts folder.
    func unavailableReason(_ action: Action) -> String? {
        switch action.kind {
        case .shell:
            return ActionRunner.commandsAvailable ? nil : String(localized: "Commands run only in the version of LaunchGrid from its website")
        case .userScript(let fileName, _, let mode):
            if Sandbox.isActive && mode == .terminal { return ActionRunner.Failure.terminalUnavailable.message }
            guard let scriptNames, !scriptNames.contains(fileName) else { return nil }
            return ActionRunner.Failure.scriptNotFound(fileName).message
        default:
            return nil
        }
    }

    /// Looks at the Application Scripts folder again, off the main thread.
    func refreshScripts() async {
        let dir = actionRunner.scriptsDirectory
        let names = await Disk.run { Set(ActionRunner.scripts(in: dir)) }
        if names != scriptNames { scriptNames = names }
    }

    func reportRunFailure(of action: Action, _ error: Error) {
        if isShown {
            showToast(String(localized: "Could not run \(action.name): \(error.localizedDescription)"))
        } else {
            onError(String(localized: "Could not run \(action.name)"), error.localizedDescription)
        }
    }

    // MARK: Action editing

    /// Opens the editor on a new action, which goes to the first free slot of the page with
    /// `pageID` (the current page when nil).
    func newAction(onPage pageID: UUID? = nil) {
        onEditAction(nil, pageID ?? grid.pages[safe: currentPage]?.id)
    }

    /// Opens the editor on the action with `id`, wherever it is (search-only ones too).
    func editAction(_ id: UUID) {
        guard let action = grid.item(id)?.action else { return }
        onEditAction(action, nil)
    }

    /// Saves what the editor made as one undo step: a new action goes to the first free slot of
    /// the page with `pageID`; an existing one is replaced where it is, or moves between its
    /// page and search-only. One removed while it was being edited comes back as new.
    func saveAction(_ action: Action, pageID: UUID? = nil) {
        let page = pageID.flatMap { id in grid.pages.firstIndex { $0.id == id } }
        apply { $0.addAction(action, page: page) }
    }

    /// Shows an action on the grid (in the first free slot) or keeps it to search only.
    func setShowsOnGrid(_ id: UUID, _ shows: Bool) {
        guard var action = grid.item(id)?.action, action.showsOnGrid != shows else { return }
        action.showsOnGrid = shows
        apply { $0.updateAction(action) }
    }

    /// Runs an action as the editor has it, unsaved, for its Test button: the grid isn't
    /// involved. Returns what went wrong, nil when it ran (or the person cancelled).
    func test(_ action: Action, argument: String?) async -> Error? {
        let started = StartedRun()
        defer { if let id = started.id { testRuns[id] = nil } }
        do {
            let plan = try ActionRunner.plan(action.kind, argument: argument)
            _ = try await actionRunner.perform(plan, activates: true) { [weak self] run in
                started.id = run.id
                self?.testRuns[run.id] = run
            }
            return nil
        } catch {
            return Launcher.isUserCancel(error) ? nil : error
        }
    }
}
