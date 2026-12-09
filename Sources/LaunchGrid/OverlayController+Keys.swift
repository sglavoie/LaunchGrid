import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension OverlayController {
    // MARK: Input

    func installMonitors() {
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleKey(event) == nil }
            return consumed ? nil : event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let consumed = MainActor.assumeIsolated { self?.handleScroll(event) == nil }
            return consumed ? nil : event
        } as Any)
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, event.window === panel, self.isVisible else { return }
                let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
                self.commandHoldChanged(alone: mods == .command)
            }
            return event
        } as Any)
        // Whether the button is held over the grid, for the tile under the pointer to sink in
        // (`TileMotion`). Only watched, never consumed: a gesture on each tile took clicks from them.
        monitors.append(NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.panel else { return }
                let down = event.type == .leftMouseDown
                if self.state.mouseDown != down { self.state.mouseDown = down }
            }
            return event
        } as Any)
    }

    /// Tab moves between the panel's controls and Space activates the focused control.
    func handleSpringCleaningKey(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)
        if code == kVK_Tab && (mods.isEmpty || mods == .shift) || code == kVK_Space && mods.isEmpty {
            return event
        }
        let key = mods.contains(.command) ? Self.shortcutKey(event) : ""
        if code == kVK_Escape {
            state.showingSpringCleaning = false
        } else if code == kVK_Return || code == kVK_ANSI_KeypadEnter {
            // Holding Return on the search result mustn't also confirm Put Away.
            guard !event.isARepeat else { return nil }
            let ticked = state.cleaningTicked
            if ticked.isEmpty { state.showingSpringCleaning = false } else { state.moveToAttic(ticked) }
        } else if key == "w" || key == "h" {
            hide()
        } else if key == "q" {
            NSApp.terminate(nil)
        } else if key == "," {
            state.showingSpringCleaning = false
            state.onOpenSettings()
        } else if key == "z" {
            state.handleUndoShortcut(mods)
        }
        return nil
    }

    func handleKey(_ event: NSEvent) -> NSEvent? {
        // Quick Look's panel: Space or ⌘Y closes it, as in Finder (Esc it handles itself).
        if let ql = event.window as? QLPreviewPanel, isVisible {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if event.characters == " " && mods.isEmpty || mods == .command && Self.shortcutKey(event) == "y" {
                ql.orderOut(nil)
                panel?.makeKey()
                return nil
            }
            return event
        }
        guard let panel, event.window === panel, isVisible else { return event }
        return handleOverlayKey(event, in: panel)
    }

    func handleOverlayKey(_ event: NSEvent, in panel: NSWindow) -> NSEvent? {
        // A key pressed with ⌘ held is a shortcut, not a look at them.
        commandHoldChanged(alone: false)
        // Let the inline text editor have its keys.
        if state.textEdit != nil {
            // While an input method composes in its field, Esc cancels the composition there.
            let composing = (panel.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
            if Int(event.keyCode) == kVK_Escape, !composing { state.textEdit = nil; return nil }
            return event
        }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(event.keyCode)
        let cmd = mods.contains(.command)
        // The Keyboard Shortcuts panel has the keys while it's up: Esc, Return or ⌘/ again close
        // it; ⌘W, ⌘Q and ⌘, still do what they say. Nothing else reaches the grid beneath it.
        if state.showingShortcuts {
            let key = cmd ? Self.shortcutKey(event) : ""
            if code == kVK_Escape || code == kVK_Return || code == kVK_ANSI_KeypadEnter || key == "/" {
                state.showingShortcuts = false
            } else if key == "w" || key == "h" {
                hide()
            } else if key == "q" {
                NSApp.terminate(nil)
            } else if key == "," {
                state.showingShortcuts = false
                state.onOpenSettings()
            }
            return nil
        }
        if state.showingSpringCleaning { return handleSpringCleaningKey(event) }
        // Mid-drag, only Esc (cancel) and ⌘1…9 (carry the items to a page) do anything, even
        // while an input method composes: committing would start a search under the drag.
        if state.drag.active && code != kVK_Escape {
            if cmd, let digit = Int(Self.shortcutKey(event)), (1...9).contains(digit) {
                state.dragGoToPage(digit - 1)
            }
            return nil
        }
        // While an input method composes, it has every key (Return commits, Esc cancels).
        if !state.drag.active, textInput.hasMarkedText(), textInput.handle(event) { return nil }

        switch code {
        case kVK_Escape:
            if state.drag.active { state.cancelDrag() }
            else if !state.query.isEmpty { state.endSearch() }
            else if state.openFolder != nil { state.closeFolder(restoringFocus: true) }
            else if state.editing { state.editing = false }
            else if !state.selection.isEmpty { state.selection.removeAll() }
            else { hide() }
            return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // A Return held through a panel's dismissal mustn't activate the item beneath it.
            guard !event.isARepeat else { return nil }
            if mods == .command {
                // Show in Finder, as in Spotlight.
                if let item = focusedOrFirstItem { state.showInFinder(item) }
            } else if mods == .control {
                showFocusedMenu()
            } else if mods == [.control, .shift] {
                showPageMenu()
            } else if state.editing && state.query.isEmpty {
                // Edit mode opens a focused folder, as a click does, to arrange it; Return again
                // renames it. A focused action opens in its editor, which renames it too.
                // Otherwise it renames the focused app, else the open folder.
                if let id = focusedID, state.openFolder == nil, let item = state.grid.item(id), item.folder != nil {
                    state.activate(item)
                } else if let id = focusedID, state.grid.item(id)?.action != nil {
                    state.editAction(id)
                } else if let id = focusedID ?? state.openFolderID {
                    state.beginRename(id)
                }
            } else {
                activateFocused()
            }
            return nil
        case kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow:
            let horizontal = code == kVK_LeftArrow || code == kVK_RightArrow
            if horizontal && !state.query.isEmpty && (cmd || mods.contains(.option)) {
                // In the search, ⌥←/→ move the caret by word and ⌘←/→ to either end.
                let left = code == kVK_LeftArrow
                editSearch {
                    if cmd { left ? $0.moveToStart() : $0.moveToEnd() }
                    else { left ? $0.moveWordLeft() : $0.moveWordRight() }
                }
            } else if cmd && horizontal {
                state.flipPage(code == kVK_LeftArrow ? -1 : 1)
            } else if mods.contains(.option) && state.editing && state.query.isEmpty && state.focusIndex != nil {
                moveFocusedItem(code)
            } else {
                moveFocus(code)
            }
            return nil
        case kVK_Delete, kVK_ForwardDelete:
            if !state.query.isEmpty {
                let back = code == kVK_Delete
                editSearch {
                    if cmd { back ? $0.deleteToStart() : $0.deleteToEnd() }
                    else if mods.contains(.option) { back ? $0.deleteWordBackward() : $0.deleteWordForward() }
                    else { back ? $0.deleteBackward() : $0.deleteForward() }
                }
            } else if event.isARepeat {
                // Holding ⌫ only edits the search; removing is one press at a time.
            } else if cmd && code == kVK_Delete && !state.editing && state.selection.isEmpty {
                // ⌘⌫ quits the focused app, when it's running (as ⌘Q would, in the app itself).
                if let id = focusedID, let app = state.grid.item(id)?.app, state.isRunning(app) {
                    state.command(.quit, app)
                }
            } else if !state.selection.isEmpty {
                state.remove(state.orderedSelection)
            } else if state.editing, let id = focusedID {
                // Stays on the item that took its place: in the folder, or where the folder was.
                state.remove([id])
                let count = focusableCount
                state.focusIndex = count > 0 ? state.focusIndex.map { min($0, count - 1) } : nil
            }
            return nil
        case kVK_Tab:
            state.flipPage(mods.contains(.shift) ? -1 : 1)
            return nil
        case kVK_PageUp, kVK_PageDown:
            state.flipPage(code == kVK_PageUp ? -1 : 1)
            return nil
        case kVK_Home, kVK_End:
            // The first or last page (of the open folder), or in the search either end of it.
            let home = code == kVK_Home
            if !state.query.isEmpty {
                editSearch { home ? $0.moveToStart() : $0.moveToEnd() }
            } else {
                let pages = state.openFolder.map { FolderLayout.pageCount(apps: $0.items.count, grid: state.grid) }
                    ?? state.grid.pages.count
                state.flipPage(home ? -pages : pages)
            }
            return nil
        default:
            break
        }

        if cmd {
            let key = Self.shortcutKey(event)
            switch key {
            case "z": state.handleUndoShortcut(mods)
            case "e": state.editing.toggle()
            // Get Info, as in Finder: the focused action's editor.
            case "i": if let id = focusedID, state.grid.item(id)?.action != nil { state.editAction(id) }
            // Search results hide the page; selecting it unseen would let ⌫ remove it.
            case "a": if state.query.isEmpty { state.selectAll() }
            case "f": if !state.query.isEmpty { state.endSearch() }
            case "g": state.groupSelection()
            case "n": state.newPage() // which clears the search and closes the folder first
            case ",": state.onOpenSettings()
            // ⌘/ (or ⌘?, as the Help menu takes it): every shortcut, by section.
            case "/", "?": state.showingShortcuts = true
            // ⌘H would hide the app around the grid, leaving its search, folder and edit mode
            // as they were; hide the grid itself. The panel can't be minimised: ⌘M would beep.
            case "w", "h": hide()
            case "m": break
            case "q": NSApp.terminate(nil)
            case "y":
                if let item = focusedOrFirstItem, let url = state.fileURL(of: item) { toggleQuickLook(url) }
            case "v":
                if let s = NSPasteboard.general.string(forType: .string) {
                    insertIntoSearch(TextLine.singleLine(s))
                }
            case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                if mods.contains(.option) {
                    // ⌥⌘1–3: a recent document shown under the results, opened with its app.
                    if let shown = state.shownRecents, let url = shown.urls[safe: Int(key)! - 1],
                       let app = state.searchResults.lazy.compactMap(\.item.app).first(where: { $0.path == shown.appPath }) {
                        state.openRecent(url, with: app)
                    }
                } else if !state.query.isEmpty {
                    // In search, the result with that number (as ⌘ held shows them).
                    if let match = state.searchResults[safe: Int(key)! - 1] { state.activateResult(match) }
                } else {
                    if state.openFolder != nil { state.closeFolder() }
                    state.goToPage(Int(key)! - 1)
                }
            default:
                return event
            }
            return nil
        }

        if mods.contains(.control) {
            guard !state.query.isEmpty else { return event }
            // The Emacs keys every macOS text field takes.
            switch Self.shortcutKey(event) {
            case "a": editSearch { $0.moveToStart() }
            case "e": editSearch { $0.moveToEnd() }
            case "b": editSearch { $0.moveLeft() }
            case "f": editSearch { $0.moveRight() }
            case "h": editSearch { $0.deleteBackward() }
            case "d": editSearch { $0.deleteForward() }
            case "w": editSearch { $0.deleteWordBackward() }
            case "u": editSearch { $0.deleteToStart() }
            case "k": editSearch { $0.deleteToEnd() }
            default: return event
            }
            return nil
        }
        if state.query.isEmpty && event.characters == " " {
            // Space selects (or deselects) the focused item.
            if !event.isARepeat, let id = focusedID { state.toggleSelection(id) }
            return nil
        }
        // Text goes through the input context, so dead keys and input methods compose;
        // what it commits arrives in `insertIntoSearch`.
        if panel.firstResponder !== textInput { panel.makeFirstResponder(textInput) }
        textInput.handle(event)
        return nil
    }

    /// The item ⌘Return and ⌘Y act on: the focused one, in search the focused or first result.
    var focusedOrFirstItem: GridItem? {
        if !state.query.isEmpty { return state.searchResults[safe: state.focusIndex ?? 0]?.item }
        return focusedID.flatMap { state.grid.item($0) }
    }

    /// The item with keyboard focus on the page or in the open folder (not search results).
    var focusedID: UUID? {
        guard state.query.isEmpty, let i = state.focusIndex else { return nil }
        if let f = state.openFolder { return f.items[safe: i]?.id }
        return state.currentItems[safe: i]?.id
    }

    /// Types into the search at its caret. Starting one closes an open folder, remembering it
    /// for `AppState.endSearch()`.
    static let topRowDigits: [Int: String] = [
        kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4", kVK_ANSI_5: "5",
        kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
    ]

    /// The key a ⌘ or ⌃ shortcut names, lowercased, as menus read it. A layout without Latin
    /// letters (Russian, Greek) names its keys by the Latin layout the person also uses, and
    /// the top row's keys are its digits wherever they are, so ⌘1 works where that key types
    /// "&" (French).
    static func shortcutKey(_ event: NSEvent) -> String {
        if let digit = topRowDigits[Int(event.keyCode)] { return digit }
        let typed = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard !typed.unicodeScalars.allSatisfy(\.isASCII) else { return typed }
        return latinKey(event.keyCode) ?? typed
    }

    /// What `keyCode` types, unshifted, on the current ASCII-capable layout.
    static func latinKey(_ keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let data = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layoutData = Unmanaged<CFData>.fromOpaque(data).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        var deadKeys: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = bytes.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) {
            UCKeyTranslate($0, keyCode, UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length).lowercased()
    }

    func insertIntoSearch(_ text: String) {
        // Text arriving mid-drag would swap the pages under the dragged icon for results.
        guard !text.isEmpty, !state.drag.active else { return }
        if state.query.isEmpty {
            state.folderBeforeSearch = state.openFolderID.map { ($0, state.folderPage) }
            state.openFolderID = nil
        }
        state.searchLine.insert(text)
    }

    /// Edits the search at its caret; emptying it ends the search.
    func editSearch(_ edit: (inout TextLine) -> Void) {
        var line = state.searchLine
        edit(&line)
        if line.text.isEmpty { state.endSearch() } else { state.searchLine = line }
    }

    /// Clears the search from the keyboard, back to the folder it was started in, if still there.
    var focusableCount: Int {
        if !state.query.isEmpty { return state.searchResults.count }
        if let f = state.openFolder { return f.items.count }
        return state.currentItems.count
    }
}
