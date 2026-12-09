import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

extension AppDelegate {
    // MARK: Windows

    var libraryActions: LibraryActions {
        LibraryActions(
            rebuild: { [weak self] style in
                // The first layout (the welcome window) fits the display; a rebuild keeps the size.
                guard let self else { return }
                self.state.build(style: style, fitToDisplay: !self.state.hasGridFile) { [weak self] in
                    self?.closeFirstRunIfDone()
                }
            },
            importAppGrid: { [weak self] done in self?.importAppGrid(done: done) },
            importLaunchpad: { [weak self] done in self?.importLaunchpad(done: done) },
            loadFile: { [weak self] done in self?.loadGridFile(done: done) },
            saveFile: { [weak self] done in self?.saveGridFile(done: done) },
            addMissing: { [weak self] in self?.showAddMissing() },
            chooseApps: { [weak self] in self?.showChooseApps() },
            hotkeyChanged: { [weak self] fallback in self?.applyHotkey(fallback: fallback) },
            dockChanged: { [weak self] in
                self?.applyDockPolicy()
                NSApp.activate()
            },
            menuBarChanged: { [weak self] in self?.applyMenuBarIcon() },
            windowModeChanged: { [weak self] in self?.overlay.modeChanged() },
            foldersChanged: { [weak self] in
                self?.startWatching()
                self?.state.rescan()
            },
            gesturesChanged: { [weak self] in self?.gestures.apply() },
            pinchUnavailable: { [weak self] in self?.gestures.pinchUnavailable ?? false },
            requestPinchAccess: { [weak self] in self?.gestures.requestPinchAccess() },
            showShortcuts: { [weak self] in self?.showShortcuts() },
            showSpringCleaning: { [weak self] in self?.showSpringCleaning() }
        )
    }

    func present<V: View>(_ key: String, title: String, resizable: Bool = false, @ViewBuilder content: (@escaping () -> Void) -> V) {
        if bringForward(key) { return }
        let close: () -> Void = { [weak self] in self?.windows[key]?.close() }
        let root = content(close)
            .motionSettings()
            .environment(state)
            .environment(\.libraryActions, libraryActions)
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: controller)
        window.title = title
        window.styleMask = resizable ? [.titled, .closable, .resizable] : [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier(key)
        window.delegate = self
        center(window)
        windows[key] = window
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Centres `window` as `center()` does, on the display with the pointer (where the grid
    /// opens) rather than the main one.
    func center(_ window: NSWindow) {
        window.center()
        let mouse = NSEvent.mouseLocation
        guard let target = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }),
              let current = window.screen ?? NSScreen.main, target != current else { return }
        let (from, to) = (current.visibleFrame, target.visibleFrame)
        let size = window.frame.size
        // The same place relative to the display, kept on it when it's smaller.
        let x = to.minX + (to.width - size.width) * ((window.frame.minX - from.minX) / max(from.width - size.width, 1))
        let y = to.minY + (to.height - size.height) * ((window.frame.minY - from.minY) / max(from.height - size.height, 1))
        // On it at every edge; a window taller than the display keeps its title bar in sight.
        window.setFrameOrigin(NSPoint(x: max(to.minX, min(x, to.maxX - size.width)),
                                      y: min(max(to.minY, y), to.maxY - size.height)))
    }

    /// Brings the open window for `key` to the front, over the grid. False when none is open.
    @discardableResult
    func bringForward(_ key: String) -> Bool {
        guard let window = windows[key] else { return false }
        overlay.hide(deactivate: false)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        return true
    }

    /// The close button and ⌘W ask before an action editor with changes goes; Cancel and Save
    /// close it directly.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.identifier?.rawValue == "actionEditor", let open = state.actionEditor, open.hasChanges else { return true }
        return confirmDiscardEditor(open)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, let key = window.identifier?.rawValue else { return }
        windows[key] = nil
        if key == "actionEditor" { state.actionEditor = nil }
        if key == "firstRun" && !state.hasGridFile {
            // Closed without choosing: start with the category layout, once the apps are found.
            state.buildWhenScanned(style: .byCategory)
        }
        // Without a Dock icon, nothing of ours is left to type into: hand focus back to the
        // app before, as hiding the grid does. Next turn, once the window is gone.
        DispatchQueue.main.async { [self] in
            // The About panel counts; the grid's own panel is checked by `isVisible`.
            let others = NSApp.windows.contains { $0.isVisible && $0.level == .normal && !($0 is OverlayPanel) }
            if !state.prefs.showInDock, !overlay.isVisible, !others, NSApp.isActive { NSApp.hide(nil) }
        }
    }

    @objc func showOverlay() { overlay.show() }

    /// The grid, with its Keyboard Shortcuts panel up (the menu-bar and Dock menus, Settings).
    @objc func showShortcuts() {
        guard state.hasGridFile else { return showFirstRun() }
        overlay.show()
        state.showingShortcuts = true
    }

    /// The grid, with its Spring Cleaning panel up (the menu-bar and Dock menus, Settings).
    @objc func showSpringCleaning() {
        guard state.hasGridFile else { return showFirstRun() }
        overlay.show()
        state.showSpringCleaning()
    }

    // The App Store asks for both pages to be reachable from inside the app.
    static let website = URL(string: "https://launchgrid.sglavoie.com/")!

    @objc func showAbout() {
        overlay.hide(deactivate: false)
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc func openSupport() { NSWorkspace.shared.open(Self.website.appendingPathComponent("support/")) }

    @objc func openPrivacyPolicy() { NSWorkspace.shared.open(Self.website.appendingPathComponent("privacy/")) }

    @objc func showSettings() {
        let actions = libraryActions
        present("settings", title: String(localized: "LaunchGrid Settings")) { _ in SettingsView(actions: actions) }
    }

    @objc func showAddMissing() {
        // Before the first layout nothing is missing yet: apps are chosen in the welcome window.
        guard state.hasGridFile else { return showFirstRun() }
        present("addMissing", title: String(localized: "Add Missing Apps"), resizable: true) { close in AddMissingAppsView(close: close) }
    }

    func closeActionEditor() { windows["actionEditor"]?.close() }

    /// From the menu-bar or Dock menu: a new action for the page the grid shows.
    @objc func newAction() { state.newAction() }

    /// Opens the action editor on `action`, or on a new action for the page with `pageID`. One
    /// editor at a time. Asking again for the one that's open brings it forward as it is: after
    /// Test, the action's own app is in front, and New Action… is the way back. Opening a
    /// different one asks first when the open one has changes.
    func showActionEditor(_ action: Action?, pageID: UUID?) {
        if let open = state.actionEditor, windows["actionEditor"] != nil {
            if open.edits(action) {
                bringForward("actionEditor")
                return
            }
            if open.hasChanges, !confirmDiscardEditor(open) {
                bringForward("actionEditor")
                return
            }
        }
        windows["actionEditor"]?.close()
        let model = ActionEditorModel(action: action, pageID: pageID, others: state.grid.allActions)
        state.actionEditor = model
        present("actionEditor", title: action == nil ? String(localized: "New Action") : String(localized: "Edit Action")) { close in
            ActionEditor(model: model, close: close)
        }
    }

    /// Asked before another action's editor replaces one with changes.
    func confirmDiscardEditor(_ model: ActionEditorModel) -> Bool {
        #if !APP_STORE
        if let answer = DebugScript.discardEditorAnswer { return answer }
        #endif
        overlay.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        let name = model.name.trimmingCharacters(in: .whitespacesAndNewlines)
        alert.messageText = model.isNew
            ? String(localized: "Discard the new action?")
            : String(localized: "Discard your changes to “\(name.isEmpty ? model.original?.name ?? "" : name)”?")
        alert.informativeText = String(localized: "The action editor is open with changes that aren't saved.")
        alert.addButton(withTitle: String(localized: "Keep Editing"))
        alert.addButton(withTitle: String(localized: "Discard"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// Asked when an action still running is run again: over the grid, which stays up.
    func confirmRunAgain(_ action: Action) -> Bool {
        #if !APP_STORE
        if let answer = DebugScript.runAgainAnswer { return answer }
        #endif
        let alert = NSAlert()
        alert.messageText = String(localized: "“\(action.name)” is still running")
        alert.informativeText = String(localized: "Run another copy of it at the same time?")
        alert.addButton(withTitle: String(localized: "Run Another Copy"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return overlay.runAlertOverGrid(alert) == .alertFirstButtonReturn
    }

    /// What an action's last background run printed, in its own window.
    func showLastOutput(_ action: Action) {
        guard let result = state.lastRun[action.id] else { return }
        windows["lastOutput"]?.close()
        present("lastOutput", title: String(localized: "Last Output of \(action.name)"), resizable: true) { close in
            LastOutputView(name: action.name, result: result, close: close)
        }
    }

    func closeLastOutput() { windows["lastOutput"]?.close() }

    @objc func showChooseApps() {
        present("chooseApps", title: String(localized: "Choose Apps"), resizable: true) { close in ChooseAppsView(close: close) }
    }

    func showFirstRun() {
        let actions = libraryActions
        present("firstRun", title: String(localized: "Welcome")) { close in FirstRunView(actions: actions, close: close) }
    }

    /// From the menu bar the grid is hidden, so the change and its undo aren't in view: confirm first.
    @objc func sortEverything() {
        overlay.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Sort everything by name?")
        alert.informativeText = state.sortEverythingDetail
        alert.addButton(withTitle: String(localized: "Sort Everything"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.sortEverything()
    }

    @objc func sortEverythingByColour() {
        overlay.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Sort everything by colour?")
        alert.informativeText = String(localized: "Apps and folders run through the colours of their icons, red to purple, with grey icons last, and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        alert.addButton(withTitle: String(localized: "Sort by Colour"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        state.sortEverythingByColour()
    }

    @objc func confirmRebuild() {
        guard state.hasScanned else {
            return showError(String(localized: "LaunchGrid is still looking for your apps"),
                             String(localized: "Rebuild once it has found them, in a moment."))
        }
        overlay.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "Rebuild the grid from scratch?")
        alert.informativeText = String(localized: "Folders, page titles and your custom order will be replaced. ⌘Z in the grid undoes it.")
        alert.addButton(withTitle: String(localized: "By Category"))
        alert.addButton(withTitle: String(localized: "Alphabetically"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        switch alert.runModal() {
        case .alertFirstButtonReturn: state.build(style: .byCategory)
        case .alertSecondButtonReturn: state.build(style: .alphabetical)
        default: return
        }
        closeFirstRunIfDone()
    }
}
