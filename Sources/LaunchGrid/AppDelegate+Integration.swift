import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

extension AppDelegate {
    // MARK: Integration

    /// Registers the global shortcut; false when macOS refused it. With a `fallback`, a refused
    /// shortcut is put back to that one in the preferences, so the next launch doesn't start
    /// without a working shortcut.
    @discardableResult
    func applyHotkey(fallback: (keyCode: UInt32, modifiers: UInt32)? = nil) -> Bool {
        // Carbon lets a second process register the same combo, so a scratch copy would fight
        // the installed one for it. Leave it to the installed copy while that one runs.
        if Preferences.isScratch && !Self.otherInstances.isEmpty {
            HotkeyService.shared.unregister()
            state.hotkeyProblem = String(localized: "This is a scratch copy: the shortcut stays with the LaunchGrid that's already running.")
            return true
        }
        guard prefs.hotkeyEnabled else {
            HotkeyService.shared.unregister()
            state.hotkeyProblem = nil
            return true
        }
        return Self.registerHotkey(prefs: prefs, state: state, fallback: fallback,
                                   register: { HotkeyService.shared.register(keyCode: $0, modifiers: $1) },
                                   activeCombo: HotkeyService.shared.activeCombo)
    }

    /// The registering half of `applyHotkey`, with the hotkey service passed in for tests.
    static func registerHotkey(prefs: Preferences, state: AppState, fallback: (keyCode: UInt32, modifiers: UInt32)?,
                               register: (UInt32, UInt32) -> Bool,
                               activeCombo: @autoclosure () -> (keyCode: UInt32, modifiers: UInt32)?) -> Bool {
        let ok = register(prefs.hotkeyKeyCode, prefs.hotkeyModifiers)
        if ok {
            state.hotkeyProblem = nil
        } else if let fallback, (fallback.keyCode, fallback.modifiers) != (prefs.hotkeyKeyCode, prefs.hotkeyModifiers),
                  register(fallback.keyCode, fallback.modifiers) {
            let refused = KeyCombo.describe(keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
            let kept = KeyCombo.describe(keyCode: fallback.keyCode, modifiers: fallback.modifiers)
            prefs.hotkeyKeyCode = fallback.keyCode
            prefs.hotkeyModifiers = fallback.modifiers
            state.hotkeyProblem = String(localized: "\(refused) couldn't be registered (macOS or another app may reserve it), so LaunchGrid kept \(kept). Pick another one.")
        } else {
            // A failed change keeps the previous shortcut registered.
            if let active = activeCombo() {
                let previous = KeyCombo.describe(keyCode: active.keyCode, modifiers: active.modifiers)
                state.hotkeyProblem = String(localized: "This shortcut couldn't be registered (macOS or another app may reserve it), so it won't open LaunchGrid. \(previous) still opens it. Pick another one.")
            } else {
                state.hotkeyProblem = String(localized: "This shortcut couldn't be registered (macOS or another app may reserve it), so it won't open LaunchGrid. Pick another one.")
            }
        }
        return ok
    }

    func warnHotkeyFailed() {
        guard prefs.hotkeyWarningDismissed != prefs.hotkeyID else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = String(localized: "LaunchGrid's shortcut couldn't be registered")
        let shortcut = KeyCombo.describe(keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
        // Only the icons that are on: the Dock icon is off by default.
        alert.informativeText = switch (prefs.showInMenuBar, prefs.showInDock) {
        case (true, true): String(localized: "\(shortcut) couldn't be registered as a global shortcut; it may be reserved by macOS or another app. Open LaunchGrid from the menu bar or Dock icon, or choose a different shortcut.")
        case (false, true): String(localized: "\(shortcut) couldn't be registered as a global shortcut; it may be reserved by macOS or another app. Open LaunchGrid from its Dock icon, or choose a different shortcut.")
        default: String(localized: "\(shortcut) couldn't be registered as a global shortcut; it may be reserved by macOS or another app. Open LaunchGrid from its menu bar icon, or choose a different shortcut.")
        }
        alert.addButton(withTitle: String(localized: "Choose Shortcut…"))
        alert.addButton(withTitle: String(localized: "Not Now"))
        // Not Now is remembered for this shortcut, so it isn't asked at every login while
        // another app keeps it; Settings still shows the problem.
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = String(localized: "Don't ask again for this shortcut")
        let answer = alert.runModal()
        if alert.suppressionButton?.state == .on { prefs.hotkeyWarningDismissed = prefs.hotkeyID }
        if answer == .alertFirstButtonReturn { showSettings() }
    }

    func applyDockPolicy() {
        NSApp.setActivationPolicy(prefs.showInDock ? .regular : .accessory)
    }

    func applyMenuBarIcon() {
        guard prefs.showInMenuBar else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
            statusItem = nil
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.target = self
            item.button?.action = #selector(statusItemClicked(_:))
            item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // The menu is otherwise only a right-click away, out of reach of VoiceOver and the keyboard.
            item.button?.setAccessibilityCustomActions([
                NSAccessibilityCustomAction(name: String(localized: "Show Menu")) { [weak self] in
                    self?.showStatusMenu()
                    return true
                },
            ])
            statusItem = item
        }
        // With VoiceOver, pressing the icon (or VoiceOver's own show-menu command) opens the
        // menu, whose first action shows the grid.
        statusItem?.menu = NSWorkspace.shared.isVoiceOverEnabled || attachesStatusMenu ? voiceOverMenu : nil
        statusItem?.button?.image = switch prefs.menuBarIconStyle {
        case .monochrome: NSImage(systemSymbolName: "square.grid.3x3.fill", accessibilityDescription: "LaunchGrid")
        case .colour: Self.colourMenuBarIcon
        }
    }

    /// The app logo (see scripts/make-icon.swift) redrawn at menu-bar size, so it stays crisp at any scale.
    static let colourMenuBarIcon: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let body = rect.insetBy(dx: 0.5, dy: 0.5)
            let shape = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)
            NSGradient(colors: [NSColor(srgbRed: 0.16, green: 0.20, blue: 0.42, alpha: 1),
                                NSColor(srgbRed: 0.36, green: 0.22, blue: 0.62, alpha: 1)])!.draw(in: shape, angle: -60)
            let colors: [NSColor] = [
                .systemPink, .systemOrange, .systemYellow,
                .systemGreen, .systemTeal, .systemBlue,
                .systemIndigo, .systemPurple, .white,
            ]
            let tile = body.width * 0.206, gap = body.width * 0.063
            let origin = (body.width - tile * 3 - gap * 2) / 2
            for i in 0..<9 {
                let c = i % 3, r = 2 - i / 3
                let tileRect = NSRect(x: body.minX + origin + CGFloat(c) * (tile + gap),
                                      y: body.minY + origin + CGFloat(r) * (tile + gap), width: tile, height: tile)
                colors[i].setFill()
                NSBezierPath(roundedRect: tileRect, xRadius: tile * 0.26, yRadius: tile * 0.26).fill()
            }
            return true
        }
        image.accessibilityDescription = "LaunchGrid"
        return image
    }()

    @objc func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            showStatusMenu()
        } else {
            // Out of the icon itself.
            let origin = sender.window.map { w in
                let f = w.convertToScreen(sender.convert(sender.bounds, to: nil))
                return CGPoint(x: f.midX, y: f.midY)
            }
            overlay.toggle(from: origin)
        }
    }

    /// Opens the menu-bar icon's menu below it.
    func showStatusMenu() {
        guard let statusItem, statusItem.menu == nil else {
            statusItem?.button?.performClick(nil)
            return
        }
        statusItem.menu = makeMenu()
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === voiceOverMenu else { return }
        menu.removeAllItems()
        for item in makeMenu().items {
            item.menu?.removeItem(item)
            menu.addItem(item)
        }
    }

    func makeMenu() -> NSMenu {
        let menu = NSMenu()
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let title = version.map { "LaunchGrid \($0)" } ?? "LaunchGrid"
        let about = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
        about.isEnabled = false
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Show LaunchGrid"), action: #selector(showOverlay), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        menu.addItem(withTitle: String(localized: "Add Missing Apps…"), action: #selector(showAddMissing), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Choose Apps…"), action: #selector(showChooseApps), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Sort Everything…"), action: #selector(sortEverything), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Sort Everything by Colour…"), action: #selector(sortEverythingByColour), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "New Action…"), action: #selector(newAction), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Spring Cleaning…"), action: #selector(showSpringCleaning), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Save Grid File…"), action: #selector(saveGridFileFromMenu), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Load Grid File…"), action: #selector(loadGridFile as () -> Void), keyEquivalent: "").target = self
        let importMenu = NSMenu()
        let appGrid = importMenu.addItem(withTitle: String(localized: "From AppGrid…"), action: #selector(importAppGrid as () -> Void), keyEquivalent: "")
        appGrid.target = self
        appGrid.isEnabled = LaunchpadImporter.appGridDatabaseURL != nil
        let launchpad = importMenu.addItem(withTitle: String(localized: "From Launchpad…"), action: #selector(importLaunchpad as () -> Void), keyEquivalent: "")
        launchpad.target = self
        launchpad.isEnabled = LaunchpadImporter.launchpadDatabaseURL != nil
        importMenu.autoenablesItems = false
        let importItem = menu.addItem(withTitle: String(localized: "Import"), action: nil, keyEquivalent: "")
        menu.setSubmenu(importMenu, for: importItem)
        menu.addItem(withTitle: String(localized: "Rebuild from Scratch…"), action: #selector(confirmRebuild), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Keyboard Shortcuts"), action: #selector(showShortcuts), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "LaunchGrid Support"), action: #selector(openSupport), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Privacy Policy"), action: #selector(openPrivacyPolicy), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: String(localized: "Quit LaunchGrid"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    /// The Dock icon's menu: the menu-bar icon's, as either can be the only one shown. The Dock
    /// adds its own Quit.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = makeMenu()
        while let last = menu.items.last, last.isSeparatorItem || last.action == #selector(NSApplication.terminate(_:)) {
            menu.removeItem(last)
        }
        for item in menu.items { item.keyEquivalent = "" }
        return menu
    }

    /// Watches the scan folders, including any not created yet; `onlyIfChanged` keeps the
    /// current watcher when that set is the same.
    func startWatching(onlyIfChanged: Bool = false) {
        let roots = prefs.scanRoots.map(\.path)
        if onlyIfChanged, (watcherPending ?? watcher?.paths) == roots { return }
        watcherPending = roots
        // Where the folders' symlinks lead is read off the main thread: on a volume that has
        // stopped answering, that waits.
        Task { [weak self] in
            let real = await Disk.run { FolderWatcher.resolve(roots) }
            // A later call (the folders changed again meanwhile) makes its own.
            guard let self, self.watcherPending == roots else { return }
            self.watcherPending = nil
            self.watcher = FolderWatcher(paths: roots, realPaths: real) { [weak self] in
                // An install produces bursts of events; scan once things settle.
                self?.rescanDebounce?.cancel()
                self?.rescanDebounce = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(1.5))
                    guard !Task.isCancelled else { return }
                    self?.state.rescan()
                }
            }
        }
    }

    func buildMainMenu() {
        let main = NSMenu()
        let appItem = main.addItem(withTitle: String(localized: "LaunchGrid"), action: nil, keyEquivalent: "")
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: String(localized: "About LaunchGrid"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "LaunchGrid Support"), action: #selector(openSupport), keyEquivalent: "").target = self
        appMenu.addItem(withTitle: String(localized: "Privacy Policy"), action: #selector(openPrivacyPolicy), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "Hide LaunchGrid"), action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: String(localized: "Quit LaunchGrid"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.setSubmenu(appMenu, for: appItem)

        let editItem = main.addItem(withTitle: String(localized: "Edit"), action: nil, keyEquivalent: "")
        let edit = NSMenu(title: String(localized: "Edit"))
        edit.addItem(withTitle: String(localized: "Undo"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: String(localized: "Redo"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: String(localized: "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: String(localized: "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: String(localized: "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: String(localized: "Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.setSubmenu(edit, for: editItem)

        let windowItem = main.addItem(withTitle: String(localized: "Window"), action: nil, keyEquivalent: "")
        let window = NSMenu(title: String(localized: "Window"))
        window.addItem(withTitle: String(localized: "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: String(localized: "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        main.setSubmenu(window, for: windowItem)
        NSApp.windowsMenu = window
        NSApp.mainMenu = main
    }
}
