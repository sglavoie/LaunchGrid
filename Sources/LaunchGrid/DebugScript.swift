#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

/// Development aid: `LAUNCHGRID_DEBUG_SCRIPT="build;show;snap:grid;quit"` drives the UI and
/// writes PNG snapshots of our windows into `LAUNCHGRID_DEBUG_DIR` (default: the temp folder).
@MainActor
enum DebugScript {
    /// The menu the "menus" step closes once it has printed it, and the item it then chooses.
    private static weak var trackedMenu: NSMenu?
    private static var menuChoice: String?
    private static var watchingMenus = false
    /// Where a held drag ("hold", "fhold", "panhold") is, for "release".
    private static var heldAt: (point: CGPoint, window: NSWindow)?
    /// The pages `Pager` last drew, for "drawn".
    static var drawnPages: ClosedRange<Int>?
    /// The menu "menuhold" built, for "menurun".
    private static var heldMenu: [MenuEntry] = []
    /// The keys the held menu's entries show, by title ("Edit Layout": "⌘E"), for scenarios.
    static var heldMenuKeys: [String: String] {
        Dictionary(heldMenu.compactMap { e in e.key.map { (e.title, $0.description) } }, uniquingKeysWith: { a, _ in a })
    }
    /// What "runagain:yes|no" answers in place of asking whether to run another copy.
    static var runAgainAnswer: Bool?
    /// What "discardeditor:yes|no" answers in place of asking to discard an editor's changes.
    static var discardEditorAnswer: Bool?
    /// What "review:keep|remove|cancel" answers in place of the grid file review sheet.
    static var reviewAnswer: NSApplication.ModalResponse?
    /// What "exportcommands:on|off" sets the save panel's "Include commands and scripts" to.
    static var includeCommandsAnswer: Bool?
    /// What "replacelayout:yes|no" answers in place of asking to replace the layout with a file.
    static var replaceAnswer: Bool?

    static func run(_ script: String, state: AppState, overlay: OverlayController, delegate: AppDelegate,
                    strict: Bool = false, completion: (@MainActor (String?) -> Void)? = nil) {
        let steps = script.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let dir = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DIR"] ?? NSTemporaryDirectory()
        Task {
            for step in steps {
                let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
                let arg = parts.count > 1 ? parts[1] : ""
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
                case "pickfolder":
                    // Settings › Library's Add Folder…: the open panel, then the folder picked kept with its bookmark.
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url, !state.prefs.extraFolders.contains(url.path) {
                        if PickedFileAccess.addFolder(url, prefs: state.prefs) {
                            delegate.libraryActions.foldersChanged()
                        }
                    }
                    print("folders: \(state.prefs.extraFolders)")
                    fflush(stdout)
                case "folders":
                    print("folders: \(state.prefs.extraFolders)")
                    fflush(stdout)
                case "addaction":
                    // "addaction:<json>": an action in the layout's JSON form, on the first free slot
                    // (or kept off the pages when "showsOnGrid" is false), as one undoable change.
                    guard let action = try? JSONDecoder().decode(Action.self, from: Data(arg.utf8)) else {
                        let message = "addaction: not an action: \(arg)"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    state.apply { g in
                        if action.showsOnGrid { g.appendToFirstFree([.action(action)]) } else { g.hiddenActions.append(action) }
                    }
                    print("addaction: \(action.name)")
                    fflush(stdout)
                case "runaction":
                    // "runaction:<name>[,argument]": runs the action named, as Return on its search result.
                    let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
                    guard let name = n.first, let action = state.grid.allActions.first(where: { $0.name == name }) else {
                        let message = "runaction: no action named \(arg)"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    state.run(action, argument: n.count > 1 ? n[1] : nil)
                case "review":
                    // "review:keep|remove|cancel" answers the grid file review sheet (printing its
                    // list as "review: [...]"); "review:ask" shows it again.
                    reviewAnswer = switch arg {
                    case "keep": .alertFirstButtonReturn
                    case "remove": .alertSecondButtonReturn
                    case "cancel": .alertThirdButtonReturn
                    default: nil
                    }
                case "replacelayout":
                    // "replacelayout:yes|no" answers "Replace your layout with …?"; "replacelayout:ask" asks.
                    replaceAnswer = arg == "ask" ? nil : arg == "yes"
                case "exportcommands":
                    // "exportcommands:on|off" presets the save panel's checkbox; "exportcommands:ask" doesn't.
                    includeCommandsAnswer = arg == "ask" ? nil : arg == "on"
                case "runagain":
                    // "runagain:yes|no" answers "run another copy?" without asking; "runagain:ask" asks again.
                    runAgainAnswer = arg == "ask" ? nil : arg == "yes"
                case "discardeditor":
                    // "discardeditor:yes|no" answers "discard the open editor's changes?"; "discardeditor:ask" asks.
                    discardEditorAnswer = arg == "ask" ? nil : arg == "yes"
                case "stopaction", "lastoutput":
                    // "stopaction:<name>" and "lastoutput:<name>": the tile menu's Stop and Show Last Output….
                    guard let action = state.grid.allActions.first(where: { $0.name == arg }) else {
                        let message = "\(parts[0]): no action named \(arg)"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    if parts[0] == "stopaction" { state.stopRuns(of: action.id) } else { state.onShowLastOutput(action) }
                case "runstatus":
                    // Each action that ran or runs: "running" (copies), or how its last run ended and its output.
                    for action in state.grid.allActions {
                        if let handle = state.runningActions[action.id] {
                            print("runstatus: \(action.name) running \(handle.runs.count)")
                        } else if let last = state.lastRun[action.id] {
                            print("runstatus: \(action.name) \(DebugUITest.describe(last.ending)) out=\(last.output.debugDescription) err=\(last.errorOutput.debugDescription)")
                        }
                        if let reason = state.unavailableReason(action) { print("runstatus: \(action.name) unavailable: \(reason)") }
                    }
                    fflush(stdout)
                case "scripts":
                    // Looks at the Application Scripts folder as the grid does when shown, and prints it.
                    await state.refreshScripts()
                    print("scripts: \(state.actionRunner.scriptsDirectory.path) \(state.scriptNames.map { $0.sorted() } ?? [])")
                    fflush(stdout)
                case "openscripts":
                    // The editor's Open Scripts Folder.
                    state.actionEditor?.openScriptsFolder()
                case "terminalapp":
                    // "terminalapp:<path>" (or empty for Terminal), as Settings › General's picker.
                    state.prefs.terminalAppPath = arg.isEmpty ? nil : arg
                case "actions":
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    for action in state.grid.allActions {
                        print("actions: \(String(decoding: (try? encoder.encode(action)) ?? Data(), as: UTF8.self))")
                    }
                    fflush(stdout)
                case "pickactionfile", "pickactionapp":
                    // "pickactionfile:<name>": the open panel, then the file picked set as what the
                    // action named opens, with its sandbox bookmark (the action editor's job, to come);
                    // "pickactionapp:<name>" sets the app it opens it with.
                    guard let action = state.grid.allActions.first(where: { $0.name == arg }),
                          case .openFile(let path, let appPath) = action.kind else {
                        let message = "\(parts[0]): no file action named \(arg)"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = parts[0] == "pickactionfile"
                    if parts[0] == "pickactionapp" { panel.allowedContentTypes = [.application] }
                    if panel.runModal() == .OK, let url = panel.url, FileAccess.rememberForAction(url) {
                        var changed = action
                        changed.kind = parts[0] == "pickactionfile" ? .openFile(path: url.path, appPath: appPath)
                            : .openFile(path: path, appPath: url.path)
                        state.apply { $0.updateAction(changed) }
                    }
                    print("\(parts[0]): \(String(describing: state.grid.item(action.id)?.action?.kind))")
                    fflush(stdout)
                case "editorpick":
                    // "editorpick": the open editor's Choose… for the file to open (an open panel).
                    state.actionEditor?.chooseFile()
                    print("editorpick: \(state.actionEditor?.filePath ?? "-")")
                    fflush(stdout)
                case "neweditor":
                    // "neweditor[:page]": the action editor on a new action for that page (the
                    // current one by default), as New Action… in the page menu.
                    state.newAction(onPage: Int(arg).flatMap { state.grid.pages[safe: $0]?.id })
                case "editaction":
                    // "editaction:<name>": the editor on the action named, as Edit Action….
                    guard let action = state.grid.allActions.first(where: { $0.name == arg }) else {
                        let message = "editaction: no action named \(arg)"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    state.editAction(action.id)
                case "editorfill", "editorsave", "editorcancel", "editortest", "editor":
                    // "editorfill:<field>=<value>" sets a field of the open editor (see
                    // ActionEditorModel.fill); "editorsave" presses Add/Save, "editorcancel" Cancel,
                    // "editortest" Test; "editor" prints its state.
                    guard let model = state.actionEditor else {
                        let message = "\(parts[0]): no action editor is open"
                        print(message); fflush(stdout)
                        if strict { completion?(message); return }
                        break
                    }
                    var failure: String?
                    switch parts[0] {
                    case "editorfill":
                        let kv = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                        if kv.count != 2 || !model.fill(kv[0], kv[1]) { failure = "editorfill: can't set \(arg)" }
                    case "editorsave":
                        if model.save(to: state) { delegate.closeActionEditor() }
                        else { failure = "editorsave: \(model.errors.joined(separator: " "))" }
                    case "editorcancel": delegate.closeActionEditor()
                    case "editortest":
                        await model.test(with: state)
                        print("editortest: \(model.testResult ?? "-")")
                    default:
                        print("editor: new=\(model.isNew) name=\(model.name) changed=\(model.hasChanges) kind=\(model.kind.rawValue) errors=\(model.errors) warnings=\(model.warnings)")
                    }
                    fflush(stdout)
                    if let failure {
                        print(failure); fflush(stdout)
                        if strict { completion?(failure); return }
                    }
                case "extrafolder":
                    // Adds a scan folder without the open panel, as Settings › Library does.
                    state.prefs.extraFolders.append(arg)
                    delegate.libraryActions.foldersChanged()
                case "mode":
                    // "mode:window" (or fullScreen, behindDock), as Settings changes it.
                    if let mode = WindowMode(rawValue: arg) {
                        state.prefs.windowMode = mode
                        overlay.modeChanged()
                    }
                case "nudgeplace":
                    // Window mode: a move AppKit makes itself (keeping the window on a smaller
                    // screen), then the screen change that places the panel, before the move's save.
                    guard let window = overlay.window else { break }
                    window.setFrameOrigin(NSPoint(x: window.frame.minX + 1, y: window.frame.minY))
                    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                    try? await Task.sleep(for: .milliseconds(600))
                    print("nudgeplace: window=\(window.frame.size) saved=\(state.prefs.windowFrames)")
                    fflush(stdout)
                case "screenchange":
                    // As if a display was added, removed or changed resolution.
                    NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                case "pages": print("pages(\(state.currentPage)):", state.grid.pages.map { $0.items.prefix(5).map(\.title) + ["#\($0.items.count)"] }); fflush(stdout)
                case "wait": try? await Task.sleep(for: .seconds(Double(arg) ?? 1))
                case "axrequest":
                    // "axrequest:secs": turns the Dock's badges on, as the Settings toggle does (which
                    // asks macOS for Accessibility), then waits up to secs for it to be allowed.
                    state.prefs.showDockBadges = true
                    if !DockBadges.permitted { DockBadges.requestAccess() }
                    let end = Date().addingTimeInterval(Double(arg) ?? 120)
                    while !DockBadges.permitted && Date() < end { try? await Task.sleep(for: .milliseconds(500)) }
                    print("axrequest: permitted=\(DockBadges.permitted)"); fflush(stdout)
                case "badgestate":
                    print("badgestate: \(state.dockBadges)"); fflush(stdout)
                case "snap": snapshot(name: arg.isEmpty ? "snap" : arg, dir: dir)
                case "dump": print(String(data: (try? GridStore.encode(state.grid)) ?? Data(), encoding: .utf8) ?? "")
                case "titleedit":
                    // Opens the rename card for the current page's title, as clicking the title does.
                    state.beginPageTitleEdit(state.currentPage)
                case "menuhold":
                    // Builds the first item's right-click menu now, for "menurun" to choose from later,
                    // as a menu left open while a rescan changes the pages.
                    if let first = state.currentItems.first { heldMenu = MenuEntry.item(first, state: state) }
                case "focusmenuhold":
                    // The ⌃Return menu of the focused item, in an open folder too, for "menurun".
                    let focused = state.focusIndex.flatMap { i in state.openFolder.map { $0.items[safe: i]?.gridItem } ?? state.currentItems[safe: i] }
                    if let focused { heldMenu = MenuEntry.item(focused, state: state) }
                case "smenuhold":
                    // The first search result's right-click menu, a search-only action's too, for "menurun".
                    if let first = state.allSearchResults.first { heldMenu = MenuEntry.item(first.item, state: state) }
                case "cmdheld":
                    // As holding ⌘ alone for a moment does: the shortcut strip and number badges.
                    state.commandHeld = arg != "off"
                case "menutitles":
                    print("menutitles: \(heldMenu.map(\.title).filter { !$0.isEmpty })"); fflush(stdout)
                case "pagemenuhold":
                    // Builds the ⋯ menu (the background's right-click menu) for "menurun", as it is
                    // over search results or an open folder.
                    heldMenu = MenuEntry.page(state: state)
                case "menurun":
                    // Chooses the entry titled `arg` (in a submenu too) of the menu "menuhold" built.
                    func find(_ entries: [MenuEntry]) -> (@MainActor () -> Void)? {
                        for e in entries {
                            switch e.kind {
                            case .action(let run) where e.title == arg: return run
                            case .submenu(let sub): if let run = find(sub) { return run }
                            default: break
                            }
                        }
                        return nil
                    }
                    if let run = find(heldMenu) { run() } else {
                        print("menurun: no \(arg)"); fflush(stdout)
                        if strict { completion?("No held menu action named '\(arg)'"); return }
                    }
                case "pagetitle":
                    // Titles the current page, as the rename card does.
                    let p = state.currentPage
                    state.apply { $0.setPageTitle(p, arg) }
                case "foldername":
                    // Renames the open folder (or the first folder on the page).
                    if let id = state.openFolder?.id ?? state.currentItems.first(where: { $0.folder != nil })?.id {
                        state.apply { $0.rename(id, to: arg) }
                    }
                case "importdb":
                    // "importdb:/path/db": imports it as from AppGrid, asking before replacing; async,
                    // so the script goes on while the alert is up.
                    let url = URL(fileURLWithPath: arg)
                    DispatchQueue.main.async { delegate.debugImport(url, from: "AppGrid") }
                case "statusmenu-attach":
                    // "on": the menu-bar icon keeps its menu, as while VoiceOver runs.
                    delegate.attachesStatusMenu = arg == "on"
                    delegate.applyMenuBarIcon()
                case "rescan":
                    // A real scan, as Rescan Now does; the script waits for it.
                    await withCheckedContinuation { done in state.rescan { done.resume() } }
                    print("rescan: \(state.installed.count) apps")
                    fflush(stdout)
                case "apps":
                    // Every app on the grid whose name contains `arg`, with its path.
                    print("apps: \(state.grid.allApps.filter { $0.name.localizedCaseInsensitiveContains(arg) }.map(\.path))")
                    fflush(stdout)
                case "missingapps":
                    // Add Missing Apps' list, names containing `arg`.
                    print("missingapps: \(state.missingApps.map(\.path).filter { arg.isEmpty || $0.localizedCaseInsensitiveContains(arg) })")
                    fflush(stdout)
                case "setenv":
                    // "setenv:NAME=value" ("NAME=" unsets it), e.g. LAUNCHGRID_DEBUG_LOGIN_STATUS mid-run.
                    let kv = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    if kv.count == 2 { if kv[1].isEmpty { unsetenv(kv[0]) } else { setenv(kv[0], kv[1], 1) } }
                case "followmove":
                    // "followmove:/old/A.app>/new/A.app", as when a bookmark finds a moved app.
                    let n = arg.components(separatedBy: ">")
                    if n.count == 2 { state.followMovedApps([n[0]: n[1]]) }
                case "motion":
                    // Whether Reduce Motion turns the animations off, as the views ask it.
                    // "motion:on|off" sets LaunchGrid's own Reduce Motion setting first.
                    if arg == "on" || arg == "off" { state.prefs.reduceMotion = arg == "on" }
                    print("motion: reduce=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) snappy=\(Motion.snappy) drag=\(AppState.dragMotion(.default) != nil) page=\(AppState.pageAnimation != nil)")
                    fflush(stdout)
                case "volumes":
                    let listed = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes"))?.sorted()
                    print("volumes: \(Volume.mountedNames().map { $0.sorted() } ?? []) listing=\(listed.map { "\($0)" } ?? "denied")")
                    fflush(stdout)
                case "savedfile":
                    // What is on disk now, not in memory.
                    let saved = try? state.store.load()
                    print("savedfile: pages=\(saved.map { $0.pages.compactMap(\.title) }.map { "\($0)" } ?? "unreadable") apps=\(saved?.allApps.count ?? 0)")
                    fflush(stdout)
                case "quit": NSApp.terminate(nil)
                default:
                    NSLog("LaunchGrid debug: unknown step \(step)")
                    if strict { completion?("Unknown debug step '\(step)'"); return }
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
            completion?(nil)
        }
    }

    /// Sends real mouse events through the panel so the SwiftUI gesture path is exercised.
    /// drag: drop item `from` into the gap at slot `to`; merge: dwell on item `to`'s centre;
    /// edge: dwell at the right edge to flip a page, then drop at slot `to`.
    /// fedge: like fdrag, dwelling at the open folder's right edge to flip its page first.
    /// finside: drag open-folder app `from` to the gap at folder slot `to`, staying inside it.
    /// hold / fhold: like drag / fdrag, without releasing ("release" does).
    /// quickdrop: drag item `from` onto the centre of item `to` and release before a merge arms.
    /// panhold: swipe the page from beside item `from` by `to` points, without releasing.
    /// edgehide: dwell at the right edge until the page flips, then hide without releasing.
    static func simulateDrag(_ kind: String, from: Int, to: Int, grab: CGFloat = 0, state: AppState, window: NSWindow,
                             overlay: OverlayController, snapDir: String) async {
        let layout = state.pageLayout
        let origin = state.drag.pagerFrame.origin, root = state.drag.rootOrigin
        func rootPoint(_ index: Int, dx: CGFloat = 0) -> CGPoint {
            let c = layout.center(index)
            return CGPoint(x: origin.x + c.x + dx, y: origin.y + c.y)
        }
        func send(_ type: NSEvent.EventType, _ p: CGPoint) {
            let h = window.contentView?.bounds.height ?? 0
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: root.x + p.x, y: h - (root.y + p.y)), modifierFlags: [],
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
            if let event { NSApp.postEvent(event, atStart: false) }
        }
        func glide(_ a: CGPoint, _ b: CGPoint, steps: Int = 12) async {
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                send(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        var start = rootPoint(from, dx: grab)
        if kind == "panhold" {
            // Between two icons, where a drag swipes the page rather than lifting an icon.
            start = rootPoint(from, dx: layout.cell.width / 2)
        }
        if kind == "fdrag" || kind == "fedge" || kind == "finside" || kind == "fhold" || kind == "fnudgehold" || kind == "fmerge" {
            let f = state.drag.folderGridFrame
            let fl = state.folderLayout
            let c = fl.center(from)
            start = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        }
        NSLog("LaunchGrid debug: active=\(NSApp.isActive) key=\(window.isKeyWindow) start=\(start)")
        send(.leftMouseDown, start)
        try? await Task.sleep(for: .milliseconds(50))
        var approach = start
        if kind == "fdrag" || kind == "fhold" || kind == "fmerge" {
            // In a short window the page gap can still be under the open folder. Leave
            // the panel first, as a person dragging out would, before aiming at that gap.
            let panel = state.drag.folderPanelFrame
            let height = (window.contentView?.bounds.height ?? 0) - root.y
            let y = panel.minY >= height - panel.maxY ? panel.minY - 40 : panel.maxY + 40
            approach = CGPoint(x: start.x, y: y)
            await glide(start, approach)
        }
        var end: CGPoint
        switch kind {
        case "merge", "fmerge":
            // fmerge: out of the open folder first, then onto page item `to`.
            end = rootPoint(to)
            // Lift the icon, then jump onto the target: a glide that a busy machine slows past
            // the reorder dwell moves the gap under the pointer, leaving nothing to merge with.
            let length = max(1, hypot(end.x - approach.x, end.y - approach.y))
            await glide(approach, CGPoint(x: approach.x + (end.x - approach.x) * 16 / length, y: approach.y + (end.y - approach.y) * 16 / length), steps: 2)
            send(.leftMouseDragged, end)
            // Hold until the target is picked, not a fixed time: on a busy machine the events
            // can be handled late and in a burst, which reads as too short a rest to merge.
            let deadline = Date().addingTimeInterval(5)
            var held = 0
            while held < 8 || (state.drag.mergeTarget == nil && Date() < deadline) {
                send(.leftMouseDragged, end)
                try? await Task.sleep(for: .milliseconds(100))
                held += 1
            }
            if state.drag.mergeTarget == nil {
                // What a failed merge saw, for a run that can't be watched (CI).
                let target = state.pageLayout.center(to)
                let pager = state.drag.pagerFrame
                NSLog("LaunchGrid debug: merge missed: active=\(state.drag.active) ids=\(state.drag.ids.count) candidate=\(String(describing: state.drag.candidate)) icon=\(state.drag.iconCenter) target=\(CGPoint(x: pager.minX + target.x, y: pager.minY + target.y)) end=\(end) pager=\(pager) iconSize=\(state.pageIconSize) gap=\(String(describing: state.drag.gap)) mode=\(RunLoop.main.currentMode?.rawValue ?? "-")")
            }
        case "quickdrop":
            end = rootPoint(to)
            await glide(approach, end, steps: 4)
            print("quickdrop: candidate=\(state.drag.candidate != nil) merge=\(state.drag.mergeTarget != nil)")
            fflush(stdout)
        case "edge":
            let frame = state.drag.pagerFrame
            let edge = CGPoint(x: frame.maxX - 10, y: frame.midY)
            await glide(start, edge)
            for _ in 0..<9 { send(.leftMouseDragged, edge); try? await Task.sleep(for: .milliseconds(100)) }
            end = rootPoint(to, dx: -layout.cell.width * 0.4)
            await glide(edge, end)
        case "fedge":
            let f = state.drag.folderGridFrame
            let edge = CGPoint(x: f.maxX - 10, y: f.midY)
            await glide(start, edge)
            for _ in 0..<12 { send(.leftMouseDragged, edge); try? await Task.sleep(for: .milliseconds(100)) }
            let c = state.folderLayout.center(to)
            end = CGPoint(x: f.minX + c.x - state.folderLayout.cell.width * 0.4, y: f.minY + c.y)
            await glide(edge, end)
        case "hold", "fhold":
            end = rootPoint(to, dx: -layout.cell.width * 0.4)
            await glide(approach, end)
            for _ in 0..<5 { send(.leftMouseDragged, end); try? await Task.sleep(for: .milliseconds(100)) }
            heldAt = (end, window)
            return
        case "nudgehold", "fnudgehold":
            // Lifts item `from`, moves it `to` points sideways (just past the drag's start) and
            // holds it there: near its own slot, as when aiming at an edge column's slot.
            end = CGPoint(x: start.x + CGFloat(to), y: start.y)
            await glide(start, end, steps: 4)
            for _ in 0..<5 { send(.leftMouseDragged, end); try? await Task.sleep(for: .milliseconds(100)) }
            heldAt = (end, window)
            return
        case "panhold":
            end = CGPoint(x: start.x + CGFloat(to), y: start.y)
            await glide(start, end)
            heldAt = (end, window)
            return
        case "finside":
            let f = state.drag.folderGridFrame
            let c = state.folderLayout.center(to)
            end = CGPoint(x: f.minX + c.x - state.folderLayout.cell.width * 0.4, y: f.minY + c.y)
            await glide(start, end)
            // Before the pointer settles the gap stays put, the move pending; after, it has moved.
            print("gap: \(String(describing: state.drag.gap)) pending=\(String(describing: state.drag.pendingGap))")
            for _ in 0..<5 { send(.leftMouseDragged, end); try? await Task.sleep(for: .milliseconds(100)) }
            print("gap: \(String(describing: state.drag.gap)) pending=\(String(describing: state.drag.pendingGap))")
            fflush(stdout)
        case "edgehold":
            // Flips to the next page at the edge and stays held there, for "release" or Esc.
            let frame = state.drag.pagerFrame
            let edge = CGPoint(x: frame.maxX - 10, y: frame.midY)
            await glide(start, edge)
            for _ in 0..<12 { send(.leftMouseDragged, edge); try? await Task.sleep(for: .milliseconds(100)) }
            heldAt = (edge, window)
            return
        case "edgehide":
            let frame = state.drag.pagerFrame
            let edge = CGPoint(x: frame.maxX - 10, y: frame.midY)
            await glide(start, edge)
            for _ in 0..<12 { send(.leftMouseDragged, edge); try? await Task.sleep(for: .milliseconds(100)) }
            print("before hide: page=\(state.currentPage) pages=\(state.grid.pages.count) dragging=\(state.drag.active)")
            fflush(stdout)
            overlay.hide()
            return
        default:
            end = rootPoint(to, dx: -layout.cell.width * 0.4 + grab)
            await glide(approach, end)
            if grab != 0 { snapshot(name: "middrag", dir: snapDir) }
        }
        try? await Task.sleep(for: .milliseconds(150))
        send(.leftMouseUp, end)
    }

    static func snapshot(name: String, dir: String, includingHidden: Bool = false) {
        for (i, window) in NSApp.windows.enumerated() where window.isVisible || includingHidden {
            guard let view = window.contentView, view.bounds.width > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(i).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            NSLog("LaunchGrid debug: wrote \(url.path)")
        }
    }
}
#endif
