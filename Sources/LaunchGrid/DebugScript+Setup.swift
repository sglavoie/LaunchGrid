#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
    static func setupStep(_ parts: [String], _ arg: String, dir: String, state: AppState, overlay: OverlayController,
        delegate: AppDelegate, strict: Bool) async -> StepResult {
        switch parts[0] {
        case "build": state.build(style: arg == "alpha" ? .alphabetical : arg == "colour" ? .byColour : .byCategory)
        case "only":
            // Before "build": exclude every app whose name or bundle ID isn't listed, e.g. "only:Maps,com.apple.Notes".
            let keep = Set(arg.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            let apps = state.selectableApps
            let kept = apps.filter { keep.contains($0.name) || keep.contains($0.bundleID ?? "") }
            state.chooseApps(include: kept, exclude: apps.filter { !kept.contains($0) })
            print("only: kept \(kept.count) of \(apps.count), missing \(keep.subtracting(kept.flatMap { [$0.name, $0.bundleID ?? ""] }).sorted())")
            fflush(stdout)
        case "size":
            // Rows x columns, e.g. "size:5x7".
            let n = arg.split(separator: "x").compactMap { Int($0) }
            if n.count == 2 { state.resize(rows: n[0], columns: n[1]) }
        case "mark":
            // Prints the wall-clock time, so a screen recording can be cut at this step.
            print("mark: \(arg) \(String(format: "%.3f", Date().timeIntervalSince1970))")
            fflush(stdout)
        case "show": overlay.show()
        case "appearance":
            // "appearance:dark|light|system": the app's appearance, as the system's would set it.
            NSApp.appearance = arg == "dark" ? NSAppearance(named: .darkAqua) : arg == "light" ? NSAppearance(named: .aqua) : nil
        case "badges":
            // "badges:/path/A.app=3|/path/B.app=•": stands in for the Dock's badges and
            // turns them on, as if Accessibility were allowed.
            var map: [String: String] = [:]
            for pair in arg.split(separator: "|") {
                let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
                if kv.count == 2 { map[AppState.badgeKey(kv[0])] = kv[1] }
            }
            DockBadges.debugBadges = map
            state.prefs.showDockBadges = true
        case "recents":
            // Prints the recent documents of the first search result's app.
            if let app = state.searchResults.first?.item.app {
                print("recents: \(state.recentDocuments(of: app).map(\.lastPathComponent)) shown=\(state.shownRecents?.urls.map(\.lastPathComponent) ?? [])")
            }
        case "activate":
            // Makes LaunchGrid the active app, as the shortcut does, so the pointer's
            // hover reaches the tiles while a script's Terminal was in front.
            NSApp.activate(ignoringOtherApps: true)
        case "hide": overlay.hide()
        case "page": state.goToPage(Int(arg) ?? 0)
        case "search": state.query = arg
        case "type":
            // Inserts at the search's caret, character by character, as typing does.
            for ch in arg { state.searchLine.insert(String(ch)) }
        case "edit": state.editing = true
        case "select": for i in (arg.split(separator: ",").compactMap { Int($0) }) where state.currentItems.indices.contains(i) {
            state.selection.insert(state.currentItems[i].id)
        }
        case "fselect": for i in (arg.split(separator: ",").compactMap { Int($0) }) {
            if let app = state.openFolder?.items[safe: i] { state.selection.insert(app.id) }
        }
        case "group": state.groupSelection()
        case "folder":
            if let f = state.grid.pages.flatMap(\.items).compactMap(\.folder).first { state.openFolder(f.id) }
        case "fpage":
            // Shows the open folder's page N, as flipping to it does.
            if let n = Int(arg), n >= 0, n < state.shownFolderPageCount { state.folderPage = n }
        case "focus": state.focusIndex = Int(arg) ?? 0
        case "rename": if let item = state.currentItems.first { state.beginRename(item.id) }
        case "renamesnap", "editsnap":
            // "renamesnap:ms,name": opens (or, open, closes) the rename card and snaps ms later,
            // within its transition; "editsnap:ms,name" turns edit mode on or off the same way.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            guard n.count == 2, let ms = Int(n[0]) else { break }
            if parts[0] == "editsnap" {
                state.editing.toggle()
            } else if state.textEdit != nil {
                state.textEdit = nil
            } else if let item = state.currentItems.first {
                state.beginRename(item.id)
            }
            try? await Task.sleep(for: .milliseconds(ms))
            snapshot(name: n[1], dir: dir)
        case "foldersnap":
            // "foldersnap:ms,name": opens the first folder (or closes the one open) and snaps
            // ms later, within its transition.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            guard n.count == 2, let ms = Int(n[0]) else { break }
            if state.openFolderID != nil {
                state.closeFolder()
            } else if let f = state.grid.pages.flatMap(\.items).compactMap(\.folder).first {
                state.openFolder(f.id)
            }
            try? await Task.sleep(for: .milliseconds(ms))
            snapshot(name: n[1], dir: dir)
        case "drawn":
            // The pages the pager draws (the rest are blank stand-ins).
            print("drawn: \(drawnPages.map { "\($0.lowerBound)...\($0.upperBound)" } ?? "-") current=\(state.currentPage)")
            fflush(stdout)
        case "settings": delegate.showSettings()
        case "tab": state.settingsTab = arg
        case "settingsheight": state.settingsHeight = Double(arg).map { CGFloat($0) }
        case "hotkeyclear":
            // Hides why the shortcut isn't registered, e.g. a scratch copy beside the installed one.
            state.hotkeyProblem = nil
        case "shoot":
            // Asks whoever reads stdout to screenshot the window titled like the first part, as
            // `screencapture -l` does with permission we lack, and waits for the file:
            // "shoot:LaunchGrid Settings,general" prints "shoot: <window number> general";
            // "shoot:grid,name" shoots the grid.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            // "grid" names the overlay, which has no title.
            guard n.count == 2, let window = n[0] == "grid" ? overlay.window
                    : NSApp.windows.first(where: { $0.isVisible && $0.title == n[0] }) else { break }
            let path = URL(fileURLWithPath: dir).appendingPathComponent("\(n[1]).png").path
            try? FileManager.default.removeItem(atPath: path)
            print("shoot: \(window.windowNumber) \(n[1])")
            fflush(stdout)
            var waited = 0
            while !FileManager.default.fileExists(atPath: path) && waited < 100 {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 1
            }
        case "windowsize":
            // Window mode: resizes the grid's window to "w,h" points, centred on its screen.
            let n = arg.split(separator: ",").compactMap { Double($0) }
            guard n.count == 2, let window = overlay.window, let v = window.screen?.visibleFrame else { break }
            window.setFrame(NSRect(x: v.midX - n[0] / 2, y: v.midY - n[1] / 2, width: n[0], height: n[1]), display: true)
        case "shootframe":
            // Like shoot, for the grid's window inset by N points (past its rounded corners and
            // close button): "shootframe:grid,36" prints "shootrect: x,y,w,h grid", in points
            // from the main screen's top left as `screencapture -R` takes them.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            guard n.count == 2, let inset = Double(n[1]), let window = overlay.window,
                  let top = NSScreen.screens.first?.frame.maxY else { break }
            let r = window.frame.insetBy(dx: inset, dy: inset)
            let path = URL(fileURLWithPath: dir).appendingPathComponent("\(n[0]).png").path
            try? FileManager.default.removeItem(atPath: path)
            print("shootrect: \(Int(r.minX)),\(Int(top - r.maxY)),\(Int(r.width)),\(Int(r.height)) \(n[0])")
            fflush(stdout)
            var waited = 0
            while !FileManager.default.fileExists(atPath: path) && waited < 100 {
                try? await Task.sleep(for: .milliseconds(100))
                waited += 1
            }
        case "open":
            // As if Finder opened the file. Async, so the script goes on while an alert is up.
            let url = URL(fileURLWithPath: arg)
            DispatchQueue.main.async { delegate.debugOpen(url) }
        case "loadfile":
            // Load Grid File… (menu bar or Settings), its panel and any alert driven from outside.
            DispatchQueue.main.async { delegate.loadGridFile(done: nil) }
        case "alert":
            // Prints the texts of the modal window up (an alert), then presses the button titled `arg`, if any.
            guard let window = NSApp.modalWindow, let view = window.contentView else {
                print("alert: none")
                fflush(stdout)
                break
            }
            @MainActor func all(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(all) }
            let views = all(view)
            let texts = views.compactMap { ($0 as? NSTextField)?.stringValue }.filter { !$0.isEmpty }
            let buttons = views.compactMap { $0 as? NSButton }
            print("alert: \(texts) buttons=\(buttons.map(\.title).filter { !$0.isEmpty })")
            fflush(stdout)
            if !arg.isEmpty { buttons.first { $0.title == arg }?.performClick(nil) }
        case "wkeys":
            // Types `text` into the window titled `title`: "wkeys:title,text"; "\r" is Return.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            // "grid" names the overlay, which has no title.
            guard n.count == 2, let window = n[0] == "grid" ? overlay.window
                    : NSApp.windows.first(where: { $0.isVisible && $0.title == n[0] }) else { break }
            for ch in n[1].replacingOccurrences(of: "\\r", with: "\r") {
                let s = String(ch)
                let code: UInt16 = s == "\r" ? UInt16(kVK_Return) : 0
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, characters: s,
                                                charactersIgnoringModifiers: s, isARepeat: false, keyCode: code) {
                        NSApp.postEvent(e, atStart: false)
                    }
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        case "menusave":
            // The menu bar's Save Grid File…, async so the script goes on while the panel is up.
            DispatchQueue.main.async { delegate.saveGridFileFromMenu() }
        case "results":
            // The search's matches, best first, and where each app lives.
            print("results: \(state.allSearchResults.map { "\($0.title) \($0.item.app?.path ?? "action")\($0.argument.map { " argument=\($0)" } ?? "")" })")
            fflush(stdout)
        case "toast":
            print("toast: \(state.toast ?? "-")")
            fflush(stdout)
        case "hideshow":
            // "hideshow:ms": hides the grid and shows it again ms later, within its fade.
            overlay.hide()
            try? await Task.sleep(for: .milliseconds(Int(arg) ?? 50))
            overlay.show()
        case "hidetwice":
            // "hidetwice:ms": hides the grid, then hides it again ms later, within its fade, as
            // a caller bringing another window forward does; prints how it ended and the saves.
            let before = AppState.debugBackgroundSaves
            overlay.hide()
            try? await Task.sleep(for: .milliseconds(Int(arg) ?? 50))
            overlay.hide(deactivate: false)
            try? await Task.sleep(for: .milliseconds(400))
            print("hidetwice: visible=\(overlay.isVisible) panelOrdered=\(NSApp.windows.contains { $0 is NSPanel && $0.isVisible && $0.alphaValue == 0 } ? "faded-but-listed" : "ok") query='\(state.query)' active=\(NSApp.isActive) saves=\(AppState.debugBackgroundSaves - before)")
            fflush(stdout)
        case "problem":
            print("problem: \(state.hotkeyProblem ?? "-")")
            fflush(stdout)
        case "loadproblem":
            // What the welcome window says about a layout that couldn't be loaded.
            print("loadproblem: \(state.loadProblem?.message ?? "-")")
            fflush(stdout)
        default: return .unhandled
        }
        return .done
    }
}
#endif
