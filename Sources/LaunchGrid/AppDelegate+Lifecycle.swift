import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

extension AppDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        state = AppState(prefs: prefs, store: GridStore(url: Self.storeURL))
        #if !APP_STORE
        // For the debug scripts: the first scan hangs this many seconds, as on a stalled volume.
        if let hang = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_SCAN_HANG"].flatMap(Double.init) {
            let scanner = state.scanner
            let first = OSAllocatedUnfairLock(initialState: true)
            state.scanner = { roots in
                if first.withLock({ let was = $0; $0 = false; return was }) { Thread.sleep(forTimeInterval: hang) }
                return scanner(roots)
            }
        }
        #endif
        #if !APP_STORE
        // For the debug scripts: how long a scan may hang before what waits for it goes ahead.
        if let s = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_SCAN_TIMEOUT"].flatMap(Double.init) {
            state.scanTimeout = .seconds(s)
        }
        #endif
        // Only the sandboxed build keeps bookmarks, so only it needs telling which apps are in use.
        if Sandbox.isActive {
            state.onAppPathsInUse = { [prefs, weak state = state as AppState?] in
                FileAccess.forgetUnused(notIn: $0, actionsInUse: state?.actionPathsInUse ?? [], prefs: prefs)
            }
            FileAccess.pathsInUse = { [weak state = state as AppState?] in state?.pathsInUse ?? [] }
            FileAccess.actionPathsInUse = { [weak state = state as AppState?] in state?.actionPathsInUse ?? [] }
        }
        FileAccess.onBookmarkFailure = { [weak self] url in
            self?.showError(String(localized: "LaunchGrid can't keep access to “\(url.lastPathComponent)”"),
                            String(localized: "LaunchGrid couldn't confirm lasting access. If this item becomes unavailable, choose it again."))
        }
        overlay = OverlayController(state: state)
        gestures = GestureWatcher(prefs: prefs, overlay: overlay)
        gestures.apply()
        state.onHide = { [weak self] in self?.overlay.hide() }
        state.onHideForLaunch = { [weak self] in
            // Long enough to see the opened tile zoom (`OpenMotion`); none of it with Reduce Motion.
            // Longer still for an icon flying to its window (`LaunchFlight`).
            let zoom = !Motion.reduced
            let flies = self?.state.launchFlight != nil
            if zoom && flies {
                // The grid fades inside the window while the icon flies on; the window goes
                // once it has landed.
                self?.state.flightFading = true
                self?.overlay.hide(deactivate: false, duration: 0.1, after: LaunchFlight.duration)
            } else {
                self?.overlay.hide(deactivate: false, duration: !zoom ? 0.12 : 0.2)
            }
        }
        state.onLaunchedBehind = { [weak self] in self?.overlay.openedBehind($0) }
        state.onError = { [weak self] title, detail in self?.showError(title, detail) }
        state.onSaveFailure = { [weak self] title, detail in self?.showSaveFailure(title, detail) }
        state.onOpenSettings = { [weak self] in self?.showSettings() }
        state.onAddMissing = { [weak self] in self?.showAddMissing() }
        state.onScanFoldersMoved = { [weak self] in
            self?.startWatching(onlyIfChanged: true)
            self?.state.rescan()
        }
        state.onEditAction = { [weak self] action, pageID in self?.showActionEditor(action, pageID: pageID) }
        state.onConfirmRunAgain = { [weak self] action in self?.confirmRunAgain(action) ?? false }
        state.onShowLastOutput = { [weak self] action in self?.showLastOutput(action) }
        state.actionRunner.terminalApp = { [prefs] in prefs.terminalApp }

        #if !APP_STORE
        if let scenario = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_UI_TEST"] {
            guard Preferences.isScratch,
                  ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DEFAULTS"]?.hasPrefix("com.sglavoie.launchgrid.uitest.") == true else {
                FileHandle.standardError.write(Data("UI tests require a scratch layout and a dedicated uitest settings domain.\n".utf8))
                exit(1)
            }
            buildMainMenu()
            applyDockPolicy()
            AppState.toursByItself = false
            DebugUITest.run(scenario, state: state, overlay: overlay, delegate: self)
            return
        }
        #endif
        // Before the first scan, so it sees the folders and apps the bookmarks reach. Resolved
        // off the main thread: one to a volume that has stopped answering could hang the launch.
        // The grid follows moved apps in the same main-actor turn their bookmarks move in: a
        // save finishing in between would see the new paths unused and forget them.
        let restored = Task { [state] in state.followMovedApps(await FileAccess.restoreInBackground(prefs: prefs)) }
        buildMainMenu()
        applyDockPolicy()
        applyMenuBarIcon()
        voiceOverObservation = NSWorkspace.shared.observe(\.isVoiceOverEnabled) { [weak self] _, _ in
            Task { @MainActor in self?.applyMenuBarIcon() }
        }
        // The grid comes out of where the pointer is.
        HotkeyService.shared.onTrigger = { [weak self] in self?.overlay.toggle(from: NSEvent.mouseLocation) }
        SettingsPaneCatalog.load()
        if !applyHotkey() {
            // After launch finishes, so the alert doesn't hold up the first scan.
            DispatchQueue.main.async { self.warnHotkeyFailed() }
        }
        if let notice = state.recoveryNotice {
            state.recoveryNotice = nil
            DispatchQueue.main.async { self.showRecoveryNotice(notice.title, notice.message, file: notice.file) }
        }

        // The hand-over from a second launch is for the installed copy, not a scratch one.
        if !Preferences.isScratch {
            DistributedNotificationCenter.default().addObserver(forName: Self.showNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.overlay.show() }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.rescan() }
        }
        // A scan folder on an external volume only exists (and can only be watched) while it's mounted.
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = Task { [weak self] in
                        guard let prefs = self?.prefs else { return }
                        // Access to what was on a volume that went is let go, so it is taken up
                        // again (and followed to a new name) when the volume returns.
                        FileAccess.releaseUnmounted(mounted: await Disk.run { Volume.mountedNames() })
                        let moves = await FileAccess.restoreInBackground(prefs: prefs)
                        self?.state.followMovedApps(moves)
                        self?.startWatching(onlyIfChanged: true)
                        self?.state.rescan()
                    }
                }
            }
        }
        // The dots under running apps.
        state.refreshRunningApps()
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.state.refreshRunningApps() }
            }
        }
        // A scratch copy hands the shortcut over while another LaunchGrid runs, and takes it back after.
        if Preferences.isScratch {
            for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
                NSWorkspace.shared.notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier == Bundle.main.bundleIdentifier else { return }
                    MainActor.assumeIsolated { _ = self?.applyHotkey() }
                }
            }
        }

        // Icons first drawn as placeholders that have now come: the tiles ask again.
        IconProvider.shared.onRedrawn = { [weak self] in
            Task { @MainActor in self?.state.iconGeneration += 1 }
        }
        IconProvider.shared.prewarm(state.grid.allApps.map(\.path))
        Task { [self] in
            await restored.value
            state.rescan { [weak self] in
                guard let self else { return }
                self.overlay.prewarm()
                #if !APP_STORE
                if let script = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_SCRIPT"] {
                    // A script rebuilds and edits the layout: only against a scratch one.
                    if Preferences.isScratch {
                        AppState.toursByItself = false
                        DebugScript.run(script, state: self.state, overlay: self.overlay, delegate: self)
                        return
                    }
                    FileHandle.standardError.write(Data("LaunchGrid: ignoring LAUNCHGRID_DEBUG_SCRIPT, which needs LAUNCHGRID_DATA_DIR (a scratch layout)\n".utf8))
                }
                #endif
                self.layoutOpenQueue.becomeReady()
                if CommandLine.arguments.contains("--show") { self.overlay.show() }
            }
            startWatching()
        }
        // Slow fallback in case FSEvents misses something (e.g. network volumes).
        periodicRescan = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.startWatching(onlyIfChanged: true)
                self?.state.rescan()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        overlay?.toggle()
        return false
    }

    /// A layout file opened from Finder. Arrives before applicationDidFinishLaunching when the
    /// double-click is what launched us.
    func application(_ application: NSApplication, open urls: [URL]) {
        layoutOpenQueue.enqueue(urls)
    }

    #if !APP_STORE

    /// The debug `open` step: as Finder opening a file, without the launch-time queue, which
    /// debug runs never make ready.
    func debugOpen(_ url: URL) { openLayout(url) }

    #endif

    /// A completed layout may have no apps but still contain pages, titles or grid size
    /// choices worth keeping. Welcome-screen exclusions precede the first layout.
    static func shouldConfirmReplacingLayout(_ state: AppState) -> Bool { state.hasGridFile }

    /// Loads a layout file, from Finder or the Load Grid File panel, asking before it replaces
    /// a grid that has apps on it. `done` gets what happened, for Settings to show.
    /// `finished` runs once it's over, whether the layout loaded or not.
    func openLayout(_ url: URL, done: (@MainActor (String) -> Void)? = nil,
                            finished: (@MainActor () -> Void)? = nil) {
        overlay.hide(deactivate: false)
        NSApp.activate()
        Task {
            var handedOn = false
            defer { if !handedOn { finished?() } }
            // Read first, off the main thread (a file on a stalled volume mustn't hang the app):
            // a file that can't be loaded shouldn't ask to replace anything.
            guard let layout = await readLayout(at: url) else { return }
            switch layout {
            case .database:
                // Asks once the database is read, and only when apps in it were found.
                handedOn = true
                importDatabase(url, from: url.lastPathComponent, done: done, finished: finished)
            case .grid(let read, let skipped):
                let name = url.deletingPathExtension().lastPathComponent
                // Nothing in the file runs while it loads; its actions wait for a look in the editor.
                guard let grid = reviewActions(in: read, name: name) else { return }
                // Said before replacing anything, as an unreadable saved layout is.
                let leftOut = skipped > 0 ? String(localized: "\(skipped) entries in “\(name)” could not be read and will be left out.") : nil
                if Self.shouldConfirmReplacingLayout(state) {
                    // A slow read may have let the grid open again meanwhile.
                    overlay.hide(deactivate: false)
                    NSApp.activate()
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Replace your layout with “\(name)”?")
                    alert.informativeText = [leftOut, String(localized: "Your current pages and folders will be replaced. ⌘Z in the grid undoes it.")]
                        .compactMap { $0 }.joined(separator: "\n\n")
                    alert.addButton(withTitle: String(localized: "Replace"))
                    alert.addButton(withTitle: String(localized: "Cancel"))
                    #if !APP_STORE
                    if let preset = DebugScript.replaceAnswer {
                        guard preset else { return }
                    } else {
                        guard alert.runModal() == .alertFirstButtonReturn else { return }
                    }
                    #else
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    #endif
                } else if let leftOut {
                    showError(String(localized: "Some of “\(name)” couldn't be read"), leftOut)
                }
                state.replaceGrid(AppState.keepingExclusions(state.grid.removedBundleIDs, in: grid, installed: state.selectableApps))
                let message = skipped > 0
                    ? String(localized: "Loaded \(url.lastPathComponent); left out \(skipped) unreadable entries")
                    : String(localized: "Loaded \(url.lastPathComponent)")
                state.showToast(message)
                done?(message)
                closeFirstRunIfDone()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The last changes would be lost on the way out: say so, so they can be kept open.
        guard let state else { return .terminateNow }
        // Only this quit came from a signal: one cancelled below leaves a later ⌘Q asking again.
        let fromSignal = quittingOnSignal
        quittingOnSignal = false
        // An action editor with changes asks first, as its close button does; a signal (a script
        // quitting the app) doesn't wait for an answer.
        if !fromSignal, let open = state.actionEditor, open.hasChanges, windows["actionEditor"] != nil,
           !confirmDiscardEditor(open) {
            bringForward("actionEditor")
            return .terminateCancel
        }
        if state.saveNow(reportingFailure: false) {
            // A failed backup refresh is separate from saving the current layout. Make the
            // warning visible even when this was the only save made before quitting, unless a
            // script is waiting for the app to quit.
            state.reportLastBackupFailure(forceAlert: true, logOnly: fromSignal)
            return .terminateNow
        }
        // Saving again on the way out would fail again, and tell it a second time.
        overlay.hide(deactivate: false, saving: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Your latest layout changes couldn't be saved")
        alert.informativeText = String(localized: "If you quit now, they'll be lost. Keep LaunchGrid open to try again once the problem is fixed, or save the layout elsewhere from Settings › Library.\n\n\(state.lastSaveError?.localizedDescription ?? "")")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Don't Quit"))
        alert.addButton(withTitle: String(localized: "Quit Anyway"))
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Commands and scripts still running aren't left behind on their own.
        state?.stopAllRuns()
        state?.saveNow(reportingFailure: false)
    }

    /// Hide LaunchGrid in the menu bar (Window mode leaves it in view): the grid hides as it
    /// does itself, so its search, open folder and edit mode don't come back with it.
    func applicationWillHide(_ notification: Notification) {
        overlay?.hide(deactivate: false)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
