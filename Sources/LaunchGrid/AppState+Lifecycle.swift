import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    /// While the overlay is hidden (an action from Settings, the menu bar or Finder), the
    /// message waits for the next time it's shown, unless that's a minute or more later.
    func showToast(_ text: String, undoable: Bool = false, sparkles: Bool = false) {
        toast = text
        toastUndoable = undoable
        toastSparkles = sparkles
        toastPostedAt = Date()
        toastTask?.cancel()
        toastTask = nil
        if isShown { scheduleToastDismissal() }
    }

    func scheduleToastDismissal() {
        let duration = toastDuration
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
            self?.toastUndoable = false
            self?.toastTask = nil
        }
    }

    func didShow() {
        refreshSuggestions()
        flightFading = false
        isShown = true
        refreshCleaningDay()
        showCount &+= 1
        tourDidShow()
        focusPrediction()
        // Another icon style chosen since: every icon is drawn again in it. macOS can go on
        // handing out the old style's icons for a few seconds after the switch: again, after that.
        let style = IconProvider.systemStyle
        if style != iconStyle {
            iconStyle = style
            regenerateIcons()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.iconStyle == style else { return }
                self.regenerateIcons()
            }
        }
        prewarmNearbyIcons()
        // Clears itself once the build-in has played (the next show is an ordinary one).
        if introPending {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.introPending = false
            }
        }
        if grid.allActions.contains(where: { if case .userScript = $0.kind { true } else { false } }) {
            Task { await refreshScripts() }
        }
        guard toast != nil, toastTask == nil else { return }
        if Date().timeIntervalSince(toastPostedAt) > 60 {
            toast = nil
            toastUndoable = false
        } else {
            scheduleToastDismissal()
        }
    }

    /// The icons of the page shown and those beside it (folders' too) first, so a page turned
    /// to never shows placeholders; the rest were rendered at launch.
    func prewarmNearbyIcons() {
        let pages = grid.pages.indices.filter { abs($0 - currentPage) <= 1 }
        IconProvider.shared.prewarm(pages.flatMap { grid.pages[$0].items.flatMap { item -> [String] in
            switch item {
            case .app(let a): [a.path]
            case .folder(let f): f.items.compactMap { if case .app(let a) = $0 { a.path } else { nil } }
            case .action: []
            }
        } })
    }

    /// Resets transient state when the overlay closes.
    func didHide() {
        commandHeld = false
        showingShortcuts = false
        showingSpringCleaning = false
        pinchScale = 1
        endFileDrag()
        launchingID = nil
        launchFlight = nil
        peekFolderID = nil
        launchingApps.removeAll()
        launchStarts.removeAll()
        mouseDown = false
        landing = nil
        introPending = false
        tourTyping?.cancel()
        tourTyping = nil
        query = ""
        openFolderID = nil
        editing = false
        focusIndex = nil
        textEdit = nil
        cancelDrag(reopeningFolder: false)
        swipeOffset = 0
        folderSwipeOffset = 0
    }

    /// Cancels a drag in progress. An edge flip may have moved the view onto the extra
    /// empty page, which goes away with the drag, so the view returns to a real page. A drag
    /// that left an open folder (which closed) puts the folder back, as it was, with
    /// `reopeningFolder`: Esc undoes the whole gesture.
    func cancelDrag(reopeningFolder: Bool = true) {
        let (wasActive, source) = (drag.active, drag.source)
        drag.cancel()
        currentPage = min(currentPage, grid.pages.count - 1)
        clampFocus()
        if reopeningFolder, wasActive, case .folder(let id) = source, openFolderID == nil,
           let loc = grid.locate(id), loc.folderIndex == nil {
            currentPage = loc.page
            openFolderID = id
            // Closing it when the drag left it dropped the focus; it comes back with the folder.
            focusIndex = drag.sourceFolderFocus
            clampFocus()
        }
        // Back on the folder page the drag started from, with keyboard focus on what's shown:
        // the drag may have shown fewer pages, or flipped to another.
        if wasActive, case .folder(let id) = source, openFolderID == id, let folder = openFolder {
            let pages = FolderLayout.pageCount(apps: folder.items.count, grid: grid)
            folderPage = min(drag.sourceFolderPage, max(pages - 1, 0))
            keepFolderFocusOnShownPage()
        }
        dragFinished()
    }

    /// After a drop or a cancelled drag: applies a scan, or moved apps, that came in meanwhile.
    func dragFinished() {
        // Closing the source folder during a drag keeps its selection until the drop.
        // An unselected app can leave other selected apps behind in that now-hidden folder.
        // Cancellation reopens it first, so those selections stay visible and are kept.
        defer { pruneSelection() }
        installedBeforeDrag = nil
        if !movesAfterDrag.isEmpty {
            let moves = movesAfterDrag
            movesAfterDrag = []
            for batch in moves { followMovedApps(batch) }
        }
        guard reconcileAfterDrag else { return }
        reconcileAfterDrag = false
        reconcile()
    }

    /// Bundle IDs and paths of the running apps, from NSWorkspace, for the dots under icons.
    func refreshRunningApps() {
        var set = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { set.insert(id) }
            if let path = app.bundleURL?.path { set.insert(path) }
        }
        if set != runningApps { runningApps = set }
        // A new app opened some other way (Finder, the Dock) has been seen too.
        let opened = prefs.newAppPaths.filter(set.contains)
        if !opened.isEmpty { prefs.newAppPaths.subtract(opened) }
        noteRunningInUse()
    }

    /// Whether `app` is running: the same copy, or any copy of its app when only one tile has it.
    func isRunning(_ app: AppRef) -> Bool {
        if runningApps.contains(app.path) { return true }
        guard let id = app.bundleID, runningApps.contains(id) else { return false }
        // Xcode and Xcode-beta share an ID: then only the copy's own path says which runs.
        return grid.allApps.filter { $0.bundleID == id }.count < 2
    }

    /// Page and folder transitions; none with Reduce Motion, so nothing slides.
    static var pageAnimation: Animation? {
        Motion.reduced ? nil : .spring(response: 0.32, dampingFraction: 0.86)
    }

    func withAnimationIfShown(_ body: () -> Void) {
        if isShown {
            withAnimation(Self.pageAnimation, body)
        } else {
            body()
        }
    }
}
