#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
    static func inputStep(_ parts: [String], _ arg: String, dir: String, state: AppState, overlay: OverlayController,
        delegate: AppDelegate, strict: Bool) async -> StepResult {
        switch parts[0] {
        case "presssnap":
            // "presssnap:name": waits (up to 10 s) for the mouse button to go down over the
            // grid, then snaps 250 ms later, while it's held.
            for _ in 0..<500 where !state.mouseDown { try? await Task.sleep(for: .milliseconds(20)) }
            try? await Task.sleep(for: .milliseconds(250))
            print("presssnap: down=\(state.mouseDown)"); fflush(stdout)
            snapshot(name: arg.isEmpty ? "press" : arg, dir: dir)
        case "film":
            // "film:ACTION|count|ms|name": does ACTION, then snaps `count` times, waiting `ms` before each (a snap takes ~200 ms itself)
            // (name-0…), to see an animation through. ACTION: show, hide, open (folder N
            // of the page, or the first), close, remove (item N), launch (item N), flip (+1/-1),
            // type (text), clear (the search), undo, none.
            let f = arg.split(separator: "|").map(String.init)
            guard f.count == 4, let count = Int(f[1]), let ms = Int(f[2]) else { break }
            let a = f[0].split(separator: "=", maxSplits: 1).map(String.init)
            let n = a.count > 1 ? Int(a[1]) : nil
            let began = CACurrentMediaTime()
            switch a[0] {
            case "show": overlay.show()
            case "hide": overlay.hide()
            case "open":
                if let n, let f = state.currentItems[safe: n]?.folder { state.openFolder(f.id) }
                else if let f = state.currentItems.compactMap(\.folder).first { state.openFolder(f.id) }
            case "close": state.closeFolder()
            case "remove": if let item = state.currentItems[safe: n ?? 0] { state.remove([item.id]) }
            case "launch": if let item = state.currentItems[safe: n ?? 0] { state.activate(item) }
            case "flip": state.flipPage(n ?? 1)
            case "type": for ch in (a.count > 1 ? a[1] : "") { state.searchLine.insert(String(ch)) }
            case "clear": state.query = ""
            case "undo": state.undo()
            default: break
            }
            for i in 0..<count {
                try? await Task.sleep(for: .milliseconds(ms))
                snapshot(name: "\(f[3])-\(i)", dir: dir)
                let w = overlay.window
                print("film: \(f[3])-\(i) at=\(Int((CACurrentMediaTime() - began) * 1000))ms alpha=\(String(format: "%.2f", w?.alphaValue ?? -1)) visible=\(w?.isVisible ?? false) launching=\(state.launchingID != nil)")
                fflush(stdout)
            }
        case "pagerframe":
            // The page grid's frame and cell size, to place a drag near its edge columns.
            print("pagerframe: \(state.drag.pagerFrame) cell=\(state.pageLayout.cell) columns=\(state.grid.columns)")
            fflush(stdout)
        case "textedit":
            // The rename or page-title card: open or not, its field's text and what an input
            // method is still composing there.
            let field = overlay.window?.firstResponder as? NSTextView
            let marked = field.flatMap { f in f.hasMarkedText() ? (f.string as NSString).substring(with: f.markedRange()) : nil }
            print("textedit: open=\(state.textEdit != nil) text='\(field?.string ?? "-")' marked='\(marked ?? "")' shown=\(state.isShown) key=\(overlay.window?.isKeyWindow == true) alpha=\(overlay.window?.alphaValue ?? -1)")
            fflush(stdout)
        case "wclick":
            // Clicks at x,y (points from the top left) in the window titled `title`: "wclick:title,x,y";
            // "-" for the untitled overlay.
            let n = arg.split(separator: ",").map(String.init)
            guard n.count == 3, let x = Double(n[1]), let y = Double(n[2]),
                  let window = NSApp.windows.first(where: { $0.isVisible && $0.title == (n[0] == "-" ? "" : n[0]) }) else { break }
            let p = NSPoint(x: x, y: (window.contentView?.bounds.height ?? 0) - y)
            window.makeKeyAndOrderFront(nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                              pressure: type == .leftMouseUp ? 0 : 1) {
                    NSApp.postEvent(e, atStart: false)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        case "movescreen":
            // Moves the overlay window onto screen N (Window mode), as dragging it there would.
            let screens = NSScreen.screens
            guard let window = overlay.window, let i = Int(arg), screens.indices.contains(i) else { break }
            let v = screens[i].visibleFrame, size = window.frame.size
            window.setFrameOrigin(NSPoint(x: v.midX - size.width / 2, y: v.midY - size.height / 2))
            try? await Task.sleep(for: .milliseconds(500))
            print("movescreen: window on \(window.screen?.displayID ?? 0), background for \(overlay.screen?.displayID ?? 0), of \(screens.map(\.displayID))")
            fflush(stdout)
        case "panel":
            let w = overlay.window
            print("panel: visible=\(w?.isVisible == true) alpha=\(w?.alphaValue ?? -1) key=\(w?.isKeyWindow == true) shown=\(state.isShown)")
            fflush(stdout)
        case "toggle":
            // Hide and show again at once, inside the fade-out.
            overlay.hide()
            overlay.show()
        case "hotkeyfire":
            // Delivers a Carbon hot-key event for our hotkey, as macOS does when it's pressed.
            var event: EventRef?
            CreateEvent(nil, OSType(kEventClassKeyboard), UInt32(kEventHotKeyPressed), 0, EventAttributes(kEventAttributeNone), &event)
            if let event {
                var id = EventHotKeyID(signature: OSType(0x4C47_5244), id: 1)
                SetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                  MemoryLayout<EventHotKeyID>.size, &id)
                print("hotkeyfire: \(SendEventToEventTarget(event, GetApplicationEventTarget()))")
                ReleaseEvent(event)
            }
            fflush(stdout)
        case "hotkeyhold":
            // Takes "keyCode,modifiers" under another ID, so registering it as our hotkey fails.
            let n = arg.split(separator: ",").compactMap { UInt32($0) }
            guard n.count == 2 else { break }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(n[0], n[1], EventHotKeyID(signature: OSType(0x484F_4C44), id: 9),
                                             GetApplicationEventTarget(), 0, &ref)
            print("hotkeyhold: \(status)")
            fflush(stdout)
        case "hotkey":
            // Register "keyCode,modifiers" directly, bypassing the scratch-copy guard.
            let n = arg.split(separator: ",").compactMap { UInt32($0) }
            guard n.count == 2 else { break }
            let ok = HotkeyService.shared.register(keyCode: n[0], modifiers: n[1])
            print("hotkey: registered=\(ok) active=\(String(describing: HotkeyService.shared.activeCombo))")
            fflush(stdout)
        case "hotkeyblock":
            // Takes "keyCode,modifiers" in a hotkey of its own, so registering it again is refused.
            let n = arg.split(separator: ",").compactMap { UInt32($0) }
            guard n.count == 2 else { break }
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(n[0], n[1], EventHotKeyID(signature: OSType(0x4C47_4442), id: 9),
                                             GetApplicationEventTarget(), 0, &ref)
            print("hotkey: blocked \(arg) status=\(status)")
            fflush(stdout)
        case "hotkeyrecord":
            // As if the Settings recorder caught "keyCode,modifiers": the same path, minus
            // the scratch-copy guard.
            let n = arg.split(separator: ",").compactMap { UInt32($0) }
            guard n.count == 2 else { break }
            let prefs = state.prefs
            let previous = (keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
            HotkeyService.shared.register(keyCode: previous.keyCode, modifiers: previous.modifiers)
            prefs.hotkeyKeyCode = n[0]
            prefs.hotkeyModifiers = n[1]
            let ok = AppDelegate.registerHotkey(prefs: prefs, state: state, fallback: previous,
                                                register: { HotkeyService.shared.register(keyCode: $0, modifiers: $1) },
                                                activeCombo: HotkeyService.shared.activeCombo)
            print("hotkey: recorded=\(arg) ok=\(ok) saved=\(prefs.hotkeyKeyCode),\(prefs.hotkeyModifiers) active=\(String(describing: HotkeyService.shared.activeCombo)) problem=\(state.hotkeyProblem ?? "-")")
            fflush(stdout)
        case "press", "click", "fpress", "fclick":
            // Long-press (or click) item N on the current page, or in the open folder.
            guard let window = overlay.window else { break }
            let folder = parts[0] == "fpress" || parts[0] == "fclick"
            let c = (folder ? state.folderLayout : state.pageLayout).center(Int(arg) ?? 0)
            let o = folder ? state.drag.folderGridFrame.origin : state.drag.pagerFrame.origin
            let (r, h) = (state.drag.rootOrigin, window.contentView?.bounds.height ?? 0)
            let p = NSPoint(x: r.x + o.x + c.x, y: h - (r.y + o.y + c.y))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                              pressure: type == .leftMouseUp ? 0 : 1) {
                    NSApp.postEvent(e, atStart: false)
                }
                if type == .leftMouseDown { try? await Task.sleep(for: .seconds(parts[0].hasSuffix("click") ? 0.05 : 1)) }
            }
        case "where", "fwhere":
            // Prints item N's centre in global display points (top left origin), for a real
            // click through the HID tap from outside, which carries modifier keys.
            guard let window = overlay.window else { break }
            let folder = parts[0] == "fwhere"
            let c = (folder ? state.folderLayout : state.pageLayout).center(Int(arg) ?? 0)
            let o = folder ? state.drag.folderGridFrame.origin : state.drag.pagerFrame.origin
            let (r, h) = (state.drag.rootOrigin, window.contentView?.bounds.height ?? 0)
            let local = NSPoint(x: r.x + o.x + c.x, y: h - (r.y + o.y + c.y))
            let screen = window.convertPoint(toScreen: local)
            let top = NSScreen.screens.first?.frame.maxY ?? 0
            print("where: \(arg) \(Int(screen.x)),\(Int(top - screen.y))"); fflush(stdout)
        case "drag", "quickdrop", "merge", "fmerge", "edge", "fdrag", "fedge", "finside", "edgehide", "edgehold", "hold", "fhold", "panhold", "nudgehold", "fnudgehold":
            // An optional third number grabs the icon that many points right of its centre.
            let n = arg.split(separator: ",").compactMap { Int($0) }
            guard let window = overlay.window, let from = n.first else { break }
            await simulateDrag(parts[0], from: from, to: n.count > 1 ? n[1] : 0, grab: CGFloat(n.count > 2 ? n[2] : 0),
                               state: state, window: window, overlay: overlay, snapDir: dir)
        case "titles": print("titles:", state.grid.pages.map { "\($0.title ?? "-") #\($0.items.count) \($0.items.first?.title ?? "")" }); fflush(stdout)
        case "sortall": state.sortEverything()
        case "sortcolour": state.sortEverythingByColour()
        case "tint":
            let t = state.backgroundTint
            print("tint: \(t.map { String(format: "%.2f,%.2f,%.2f", $0.red, $0.green, $0.blue) } ?? "none") on=\(state.prefs.tintFromBackground)")
            fflush(stdout)
        case "tintpref": state.prefs.tintFromBackground = arg != "off"
        case "fit":
            let fit = state.suggestedGridSize
            print("fit: \(fit.rows)x\(fit.columns) grid=\(state.grid.rows)x\(state.grid.columns) pager=\(Int(state.drag.pagerSize.width))x\(Int(state.drag.pagerSize.height))")
            fflush(stdout)
        case "hues":
            print("hues: \(state.grid.pages.map { $0.items.map { "\($0.title)=\($0.colourHue.map { String(format: "%.2f", $0) } ?? "-")" } })")
            fflush(stdout)
        case "windows":
            print("windows: \(NSApp.windows.filter(\.isVisible).map { "\($0.title.isEmpty ? "(untitled)" : $0.title) \(Int($0.frame.width))x\(Int($0.frame.height))" })")
            fflush(stdout)
        case "statusmenu": print("statusmenu: \(delegate.makeMenu().items.map(\.title).filter { !$0.isEmpty })"); fflush(stdout)
        case "rebuildaction": delegate.libraryActions.rebuild(arg == "alpha" ? .alphabetical : .byCategory)
        case "warnhotkey":
            // The alert a shortcut refused at launch brings up; async, as it waits for an answer.
            DispatchQueue.main.async { delegate.warnHotkeyFailed() }
            print("warnhotkey: dismissed=\(state.prefs.hotkeyWarningDismissed ?? "-")")
            fflush(stdout)
        case "autoadd":
            // "autoadd:on" or "off", as the switch in Settings › General does.
            state.prefs.autoAddApps = arg == "on"
        case "sortmenu":
            // Sort Everything… in the menu-bar icon's menu; async, as its alert waits for an answer.
            DispatchQueue.main.async { delegate.sortEverything() }
        case "confirmrebuild":
            // Rebuild from Scratch… in the menu-bar icon's menu; async, as its alert waits for an answer.
            DispatchQueue.main.async { delegate.confirmRebuild() }
        case "dockmenu": print("dockmenu: \(delegate.applicationDockMenu(NSApp)?.items.map(\.title).filter { !$0.isEmpty } ?? [])"); fflush(stdout)
        case "about": delegate.showAbout()
        case "frames": print("frames: \(state.prefs.windowFrames.count) saved (\(Preferences.windowFrameWrites) writes), \(state.prefs.windowFrames)"); fflush(stdout)
        case "rootframes":
            // Where root coordinates start in the overlay, and the frames menus and the
            // candidate window are placed from.
            print("rootframes: origin=\(state.drag.rootOrigin) menubutton=\(state.drag.menuButtonFrame) field=\(SearchComposition.shared.fieldFrame) window=\(overlay.window?.frame ?? .zero)")
            fflush(stdout)
        case "framesfill":
            // Saved frames for N displays that aren't connected, as years of docks and projectors leave.
            for i in 0..<(Int(arg) ?? 0) { state.prefs.windowFrames["display-FAKE-\(i)"] = "{{0, 0}, {800, 600}}" }
        case "framesave":
            // Saves "w,h" as the Window-mode frame for every connected display, as if resized there.
            let n = arg.split(separator: ",").compactMap { Double($0) }
            guard n.count == 2 else { break }
            for s in NSScreen.screens { state.prefs.windowFrames[s.frameKey] = NSStringFromRect(NSRect(x: s.visibleFrame.minX, y: s.visibleFrame.minY, width: n[0], height: n[1])) }
        case "fakeinstall":
            // As if a scan found a newly installed app "Name" (nothing is put on disk).
            let app = InstalledApp(bundleID: "com.example.fake.\(arg.lowercased())", path: "/Applications/\(arg).app", name: arg)
            state.catalogScanned(state.installed + [app])
        case "icongen":
            // Bumped each time a scan finds icons changed on disk and redraws them.
            print("icongen: \(state.iconGeneration)")
            fflush(stdout)
        case "regenicons":
            state.regenerateIcons { print("regenicons: done"); fflush(stdout) }
        case "movetopage":
            // Moves the first item of the current page to page N (0-based), as Move to Page does.
            if let first = state.currentItems.first, let p = Int(arg) { state.moveToPage([first.id], page: p) }
        case "release":
            // Releases a held drag where it is.
            guard let (p, window) = heldAt else { break }
            heldAt = nil
            let (r, h) = (state.drag.rootOrigin, window.contentView?.bounds.height ?? 0)
            if let e = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: r.x + p.x, y: h - (r.y + p.y)), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 0) {
                NSApp.postEvent(e, atStart: false)
            }
        default: return .unhandled
        }
        return .done
    }
}
#endif
