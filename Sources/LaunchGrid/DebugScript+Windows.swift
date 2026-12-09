#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
    static func windowsStep(_ parts: [String], _ arg: String, dir: String, state: AppState, overlay: OverlayController,
        delegate: AppDelegate, strict: Bool) async -> StepResult {
        switch parts[0] {
        case "missing": delegate.showAddMissing()
        case "choose": delegate.showChooseApps()
        case "welcome": delegate.showFirstRun()
        case "datafolder": state.showDataFolder() // as Settings › Library's button
        case "browseapp":
            // Browse for App… (Settings › Library › Add Missing Apps), adding what is picked.
            let picked = AppBrowser.pick(scannedPaths: Set(state.installed.map(\.path)))
            state.addApps(picked)
            print("browseapp: \(picked.map(\.path))")
            fflush(stdout)
        case "bookmarks":
            print("bookmarks: \((Preferences.appDefaults.dictionary(forKey: "bookmarks") ?? [:]).keys.sorted())")
            fflush(stdout)
        case "undo": state.undo()
        case "redo": state.redo()
        case "deletepage": state.deleteCurrentPage()
        case "hideafter":
            // "hideafter:off": opened apps open behind the grid, which stays up.
            state.prefs.hideAfterLaunch = arg != "off"
        case "launch":
            // Opens app N of the current page, as a click does.
            if case .app(let a)? = state.currentItems[safe: Int(arg) ?? 0] { state.launch(a) }
        case "front":
            // The app in front, and whether we are active or hidden.
            print("front: \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-") active=\(NSApp.isActive) hidden=\(NSApp.isHidden)")
            fflush(stdout)
        case "closewin":
            // Closes the window titled `arg`, as its close button does.
            NSApp.windows.first { $0.title == arg && $0.isVisible }?.performClose(nil)
        case "patterncolor":
            // Picks a pattern (a colour with no sRGB value) for Settings' open colour well
            // through the colour panel, as dragging an image there does; prints the hex kept.
            let image = NSImage(size: NSSize(width: 4, height: 4))
            if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                          samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
                for x in 0..<4 { for y in 0..<4 { rep.setColor(.systemBlue, atX: x, y: y) } }
                image.addRepresentation(rep)
            }
            @MainActor func wells(in view: NSView) -> [NSColorWell] {
                if let well = view as? NSColorWell { return [well] }
                return view.subviews.flatMap(wells)
            }
            let found = NSApp.windows.compactMap(\.contentView).flatMap(wells)
            found.first?.activate(true)
            NSColorPanel.shared.color = NSColor(patternImage: image)
            try? await Task.sleep(for: .milliseconds(300))
            print("patterncolor: wells=\(found.count) hex=\(state.prefs.solidColorHex)"); fflush(stdout)
            found.first?.deactivate()
            NSColorPanel.shared.close()
        case "bg":
            // "bg:wallpaper", or "bg:/path/to/picture" for a custom image.
            if arg.hasPrefix("/") {
                state.prefs.customImagePath = arg
                state.prefs.background = .image
            } else if let style = BackgroundStyle(rawValue: arg) {
                state.prefs.background = style
            }
        case "blur": state.prefs.blurRadius = Double(arg) ?? 0
        case "showsnap":
            // "showsnap:ms,name[,/picture]": shows the overlay (with that custom picture, as if
            // shown on another display with its own) and snaps it ms later, before the runner's pause.
            let n = arg.split(separator: ",", maxSplits: 2).map(String.init)
            guard n.count >= 2, let ms = Int(n[0]) else { break }
            if n.count == 3 { state.prefs.customImagePath = n[2] }
            overlay.show()
            try? await Task.sleep(for: .milliseconds(ms))
            snapshot(name: n[1], dir: dir)
        case "origin":
            // Where the grid came out of on its last show, and where the pointer is.
            let m = NSEvent.mouseLocation
            let sf = delegate.statusButtonScreenFrame.map { "\(Int($0.midX)),\(Int($0.midY))" } ?? "none"
            print("origin: \(state.showOrigin.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil") mouse=\(Int(m.x)),\(Int(m.y)) status=\(sf)")
            fflush(stdout)
        case "wow":
            // The first-impression pass's state at a glance.
            let layout = state.pageLayout
            let p = PointerDrift.shared.position
            print("wow: inset=\(Int(layout.inset)) cell=\(Int(layout.cell.width))x\(Int(layout.cell.height)) icon=\(Int(state.pageIconSize)) pointer=\(p.x),\(p.y) tilt=\(String(format: "%.2f", state.drag.tilt)) wave=\(state.sortWave) celebrating=\(state.celebrating?.rawValue ?? "-") firsts=\(state.prefs.firstsSeen.sorted()) sparkles=\(state.toastSparkles) toast='\(state.toast ?? "-")' sounds=\(Sounds.requested) soundsOn=\(Sounds.enabled) engine=\(Sounds.engineRunning) recents=\(state.recents.prefix(8).map(\.title)) suggestions=\(state.suggestions.map(\.title)) predicted=\(state.predictedID.flatMap { state.grid.item($0)?.title } ?? "-")")
            fflush(stdout)
        case "tiltwatch":
            // "tiltwatch:secs": the most the dragged icon leaned over the next secs, printed then.
            let secs = Double(arg) ?? 2
            Task { @MainActor in
                var most = 0.0, samples = 0
                let end = Date().addingTimeInterval(secs)
                while Date() < end {
                    most = max(most, abs(state.drag.tilt))
                    samples += state.drag.tilt != 0 ? 1 : 0
                    try? await Task.sleep(for: .milliseconds(15))
                }
                print("tiltwatch: most=\(String(format: "%.2f", most)) leaning=\(samples) now=\(String(format: "%.2f", state.drag.tilt))")
                fflush(stdout)
            }
        case "firstsreset":
            state.prefs.firstsSeen = [AppState.firstsChecked]
        case "tour":
            // "tour": starts the first-run tour; "tour:pending" as after the first layout
            // (it starts at the next show); "tour:next", "tour:end".
            switch arg {
            case "pending": state.tourPending = true
            case "next": state.advanceTour()
            case "end": state.endTour()
            default: state.startTour()
            }
        case "tourstate":
            print("tour: step=\(state.tourStep.map { "\($0)" } ?? "-") query='\(state.query)' answer=\(state.searchAnswer?.value ?? "-") toast='\(state.toast ?? "-")' undoable=\(state.canUndo) firsts=\(state.prefs.firstsSeen.sorted())")
        case "sounds":
            // "sounds:on|off": the optional sounds.
            state.prefs.playSounds = arg == "on"
        case "suggest":
            // "suggest:on|off": the suggestions row, worked out again at once.
            state.prefs.showSuggestions = arg == "on"
            state.refreshSuggestions()
            print("suggest: \(state.suggestions.map(\.title))")
            fflush(stdout)
        case "recorduse":
            // "recorduse:N,count": opens of item N of the page, as if opened that many times now.
            let n = arg.split(separator: ",").compactMap { Int($0) }
            if let i = n.first, let item = state.currentItems[safe: i] {
                for _ in 0..<(n.count > 1 ? n[1] : 1) { state.recordUse(item) }
            }
        case "age":
            // "age:DAYS": spring cleaning's clock moved on that many days from now, so what
            // isn't used in between fades and is offered for putting away.
            let days = Double(arg) ?? 0
            let start = Date()
            state.clock = { start.addingTimeInterval(days * 24 * 3600) }
            state.iconGeneration += 1
        case "spring":
            // "spring": prints what spring cleaning offers and each tile's fade on the page;
            // "spring:open" opens its panel, "spring:untick=N" unticks row N.
            if arg == "open" { state.showSpringCleaning() }
            if arg.hasPrefix("untick="), let n = Int(arg.dropFirst(7)),
               let candidate = state.cleaningCandidates[safe: n] { state.cleaningUnticked.insert(candidate.id) }
            let fades = state.currentItems.map { "\($0.title)=\(String(format: "%.2f", state.cleaningFade($0)))" }
            print("spring: panel=\(state.showingSpringCleaning) offered=\(state.cleaningCandidates.map(\.item.title)) ticked=\(state.cleaningTicked.count) attic=\(state.attic.map { "\($0.name):\($0.apps.map(\.name))" } ?? "-") page=\(state.currentPage) fades=\(fades)")
            fflush(stdout)
        case "showfrom":
            // "showfrom:fx,fy[,ms,name]": shows the overlay as if called from that point of
            // the screen under the pointer (fractions from its top left, as a hot corner or
            // the pointer at the shortcut would), prints where that lands, and snaps ms later.
            let n = arg.split(separator: ",").map(String.init)
            guard n.count >= 2, let fx = Double(n[0]), let fy = Double(n[1]) else { break }
            let mouse = NSEvent.mouseLocation
            let f = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.frame ?? .zero
            overlay.show(from: CGPoint(x: f.minX + fx * f.width, y: f.maxY - fy * f.height))
            print("showfrom: origin=\(state.showOrigin.map { "\(Int($0.x)),\(Int($0.y))" } ?? "nil") root=\(Int(state.drag.rootSize.width))x\(Int(state.drag.rootSize.height))")
            fflush(stdout)
            if n.count == 4, let ms = Int(n[2]) {
                try? await Task.sleep(for: .milliseconds(ms))
                snapshot(name: n[3], dir: dir)
            }
        case "blursweep":
            // "blursweep:10-30": one radius every 30 ms, as dragging the slider does.
            let ends = arg.split(separator: "-").compactMap { Int($0) }
            guard ends.count == 2, ends[0] <= ends[1] else { break }
            for r in ends[0]...ends[1] {
                state.prefs.blurRadius = Double(r)
                try? await Task.sleep(for: .milliseconds(30))
            }
        case "space":
            // As if the Space changed.
            NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        case "renders":
            print("renders: blurs=\(ImageBlurCache.shared.renders) evicted=\(ImageBlurCache.shared.evictions) heldMB=\(ImageBlurCache.shared.heldBytes >> 20) wallpaperLookups=\(BackgroundView.wallpaperLookups) itemMenus=\(MenuEntry.builds)")
            fflush(stdout)
        case "keys":
            // Comma-separated virtual key codes or literal characters, each optionally after
            // modifiers, e.g. "keys:n,o,125,opt+51,ctrl+a,36". "char@code" sends both, as a
            // layout does where that key types another letter: "cmd+я@6" is ⌘Z on Russian.
            guard let window = overlay.window else { break }
            let modifierNames: [String: NSEvent.ModifierFlags] = ["cmd": .command, "opt": .option, "ctrl": .control, "shift": .shift]
            for var token in arg.split(separator: ",").map(String.init) {
                var flags: NSEvent.ModifierFlags = []
                while let plus = token.firstIndex(of: "+"), plus != token.startIndex,
                      let flag = modifierNames[String(token[..<plus])] {
                    flags.insert(flag)
                    token = String(token[token.index(after: plus)...])
                }
                var code = UInt16(token).flatMap { token.count > 1 ? $0 : nil }
                var chars = code == nil ? token : ""
                if let at = token.lastIndex(of: "@"), at != token.startIndex, let c = UInt16(token[token.index(after: at)...]) {
                    (chars, code) = (String(token[..<at]), c)
                }
                let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                             windowNumber: window.windowNumber, context: nil, characters: chars,
                                             charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code ?? 0)
                if let event { NSApp.postEvent(event, atStart: false) }
                try? await Task.sleep(for: .milliseconds(120))
            }
        case "menus":
            // Prints each menu that opens, then closes it, so keyboard menus can be checked;
            // "menus:Select" also chooses the item with that title.
            menuChoice = arg.isEmpty ? nil : arg
            if watchingMenus { break }
            watchingMenus = true
            NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
                // Menus post this on the main thread.
                nonisolated(unsafe) let menu = note.object as? NSMenu
                MainActor.assumeIsolated { trackedMenu = menu }
                // Menu tracking runs the loop in its own mode, which the common modes include.
                let timer = Timer(timeInterval: 0.3, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let menu = trackedMenu else { return }
                        print("menu: \(menu.items.map { $0.isEnabled ? $0.title : "(\($0.title))" }.filter { !$0.isEmpty })")
                        fflush(stdout)
                        menu.cancelTracking()
                        if let choice = menuChoice, let i = menu.items.firstIndex(where: { $0.title == choice }) {
                            menu.performActionForItem(at: i)
                        }
                    }
                }
                RunLoop.main.add(timer, forMode: .common)
            }
        case "state":
            print("state: page=\(state.currentPage) query='\(state.searchLine.beforeCaret)|\(state.searchLine.afterCaret)' focus=\(String(describing: state.focusIndex)) folder=\(state.openFolder?.name ?? "-") folderPage=\(state.folderPage) shown=\(state.isShown) editing=\(state.editing) pages=\(state.grid.pages.count) selected=\(state.selection.count) dragging=\(state.drag.active) swipe=\(Int(state.swipeOffset)) fswipe=\(Int(state.folderSwipeOffset)) spage=\(state.searchPage)")
            if state.openFolder != nil { print("folderframe: \(state.drag.folderGridFrame) pager=\(state.drag.pagerFrame)") }
            if let f = state.openFolder { print("folder: \(f.items.count) apps, first \(f.items.prefix(3).map(\.title)), last \(f.items.suffix(3).map(\.title))") }
            fflush(stdout)
        case "searchbench":
            // "searchbench:N": times ranking search results as each prefix of a few queries is
            // typed, over the grid's items repeated N times (default 3), as on a larger Mac.
            let copies = max(1, Int(arg) ?? 3)
            let items = Array(repeating: state.grid.allSearchItems, count: copies).flatMap { $0 }
            let usage = state.prefs.usage
            var times: [Double] = []
            for q in ["safari", "vsc", "micro word", "settings", "xq", "time in tokyo"] {
                for n in 1...q.count {
                    let prefix = String(q.prefix(n))
                    let t0 = CACurrentMediaTime()
                    _ = Search.results(in: items, query: prefix, usage: { usage.score($0) })
                    _ = Answer.answer(for: prefix)
                    times.append((CACurrentMediaTime() - t0) * 1000)
                }
            }
            let sorted = times.sorted()
            print(String(format: "searchbench: items=%d keystrokes=%d p50=%.2fms p95=%.2fms max=%.2fms", items.count, times.count,
                         sorted[sorted.count / 2], sorted[Int(Double(sorted.count - 1) * 0.95)], sorted.last ?? 0))
            fflush(stdout)
        case "gestures":
            // The pinch and hot corner state: whether only the desktop is under the pointer,
            // the pinch's scale, the window's alpha.
            print("gestures: desktop=\(GestureWatcher.desktopUnderPointer()) pinchScale=\(String(format: "%.3f", state.pinchScale)) alpha=\(String(format: "%.2f", overlay.window?.alphaValue ?? -1)) shown=\(state.isShown) visible=\(overlay.isVisible) pinch=\(state.prefs.pinchToOpen) corner=\(state.prefs.hotCorner.rawValue)")
            fflush(stdout)
        case "gesturepref":
            // "gesturepref:pinch,bottomRight": turns the pinch on (or "nopinch") and sets the hot corner.
            let parts = arg.split(separator: ",").map(String.init)
            state.prefs.pinchToOpen = parts.first == "pinch"
            state.prefs.hotCorner = HotCorner(rawValue: parts.count > 1 ? parts[1] : "none") ?? .none
            delegate.gestures.apply()
        case "showstats":
            // Every show's time to its first frame this run: the cold one, then warm p50/p95.
            print("showstats: \(ShowTiming.summary) all=\(ShowTiming.samples.map { Int($0) })"); fflush(stdout)
        case "polish":
            // The motion and feedback state (`Polish.swift`), which snaps alone can't show.
            print("polish: showms=\(ShowTiming.lastMilliseconds.map { String(format: "%.1f", $0) } ?? "-") haptics=\(Haptics.count) bounces=\(state.bounceCount) launching=\(state.launchingID.flatMap { state.grid.item($0)?.title } ?? "-") pulse=\(state.launchPulse.count) landing=\(state.landing == nil ? "-" : "now") lastLanding='\(Landing.last)' flight='\(LaunchFlight.last)' toast='\(state.toast ?? "-")' undoable=\(state.toastUndoable) running=\(state.runningApps.count) runningShown=\(state.currentItems.filter { $0.app.map(state.isRunning) ?? false }.map(\.title)) intro=\(state.introPending) suggestions=\(state.noResultSuggestions.map(\.name)) results=\(state.searchResults.prefix(6).map(\.title))")
            let tints = state.currentItems.prefix(6).map { item -> String in
                guard case .app(let a) = item, let t = IconProvider.shared.tint(a.path) else { return "\(item.title)=-" }
                return "\(item.title)=" + String(format: "%.2f,%.2f,%.2f", t.red, t.green, t.blue)
            }
            print("polish3: ql=\(overlay.isQuickLooking) cmdHeld=\(state.commandHeld) answer=\(state.searchAnswer.map { "\($0.question)=\($0.value) (\($0.note ?? "-"))" } ?? "-") tip=\(state.currentTip?.rawValue ?? "-") focus=\(String(describing: state.focusIndex)) pasteboard='\(NSPasteboard.general.string(forType: .string) ?? "-")' chip=\(KeywordChip.split(state, line: state.searchLine).map { "\($0.keyword)|\($0.beforeCaret)" } ?? "-") key=\(overlay.window?.isKeyWindow == true) qlAbove=\(overlay.isQuickLooking ? String(describing: (NSApp.orderedWindows.firstIndex { $0 is QLPreviewPanel } ?? 99) < (NSApp.orderedWindows.firstIndex { $0 === overlay.window } ?? -1)) : "-") qlLevel=\(overlay.isQuickLooking ? QLPreviewPanel.shared().level.rawValue : -1) gridLevel=\(overlay.window?.level.rawValue ?? -1)")
            print("filedrag: \(state.fileDrag.map { d in "files=\(d.urls.map(\.lastPathComponent)) openers=\(d.openers.count) target=\(d.target.flatMap { state.grid.item($0)?.title } ?? "-")" } ?? "-") folder=\(state.openFolder?.name ?? "-") page=\(state.currentPage) shown=\(state.isShown) alpha=\(overlay.window?.alphaValue ?? -1)")
            print("polish2: launchingApps=\(state.launchingApps.compactMap { state.grid.item($0)?.title }) peek=\(state.peekFolderID.flatMap { state.grid.item($0)?.title } ?? "-") new=\(state.grid.allApps.filter(state.isNew).map(\.title)) tints=\(tints)")
            fflush(stdout)
        default: return .unhandled
        }
        return .done
    }
}
#endif
