import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// What Quick Look (⌘Y) shows: the focused app or file.
    let preview = PreviewSource()

    // Quick Look finds its controller up the key window's responder chain. These overrides come
    // from a nonisolated NSObject category, but Quick Look only calls them on the main thread.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { preview.url != nil }
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = preview
            // Over the grid, which floats above other windows (above the menu bar in Full Screen).
            panel.level = NSWindow.Level(rawValue: level.rawValue + 1)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            preview.url = nil
            // Typing goes to the search again.
            if isVisible { makeKey() }
        }
    }
}

/// The one item Quick Look previews.
final class PreviewSource: NSObject, QLPreviewPanelDataSource {
    var url: URL?

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { url as NSURL? }
}

/// Owns the overlay window: showing, hiding, placement, keyboard and scroll input.
@MainActor
final class OverlayController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var panel: OverlayPanel?
    private var panelMode: WindowMode?
    private var host: NSHostingView<AnyView>?
    /// First responder while the panel is up, so input methods compose into the search.
    private let textInput = SearchInputView()
    private var monitors: [Any] = []
    /// The display the panel and its background belong to.
    private(set) var screen: NSScreen?
    private var scrollAccumulator: CGFloat = 0
    /// Whether the trackpad gesture under way goes up and down, taken from its first movement
    /// so a slightly slanted swipe doesn't switch axis halfway.
    private var scrollIsVertical: Bool?
    /// What a trackpad swipe began on. When that changes mid-gesture (a folder closed with Esc,
    /// a search typed), the rest of the gesture is dropped rather than turning another pager.
    private enum SwipeTarget: Equatable { case grid, folder(UUID), search }
    private var swipeTarget: SwipeTarget?
    private var swipeAbandoned = false
    /// When the last mouse-wheel event came, to tell one burst of them from the next.
    private var lastWheelEvent = Date.distantPast
    /// Bumped by every show and hide, so a fade-out that was overtaken doesn't order the panel out.
    private var visibilityGeneration = 0
    /// The last app opened behind the grid while it stayed up ("Hide after opening an app"
    /// off), brought forward when the grid hides.
    private(set) var launchedBehind: NSRunningApplication?
    /// A window frame waiting to be saved once a move stops.
    private var frameSaveTask: Task<Void, Never>?

    var isVisible: Bool { panel?.isVisible == true && state.isShown }
    var window: NSWindow? { panel }

    init(state: AppState) {
        self.state = state
        super.init()
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible, !self.keepThroughFocusChange() else { return }
                self.hide()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.placePanel() }
        }
        // The panel joins every Space, so it follows a switch unless asked to hide.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isVisible, self.state.prefs.hideOnSpaceChange else { return }
                self.hide(deactivate: false)
            }
        }
        installMonitors()
        textInput.onInsert = { [weak self] in self?.insertIntoSearch($0) }
        state.onQuickLook = { [weak self] in self?.toggleQuickLook($0) }
        state.onShowPageMenu = { [weak self] in self?.showPageMenu() }
        state.onDragOut = { [weak self] in self?.dragOut($0, url: $1) ?? false }
        state.rootRect = { [weak self] in self?.rootRect($0) }
        state.onKeepThroughFocusChange = { [weak self] in self?.focusGraceUntil = Date().addingTimeInterval(2) }
    }

    /// Until then, losing the keyboard to another app (one brought forward as the app in front
    /// quits from the grid) takes it back rather than hiding the grid.
    private var focusGraceUntil = Date.distantPast

    /// Within the grace period: takes the keyboard back shortly, and returns true.
    private func keepThroughFocusChange() -> Bool {
        guard Date() < focusGraceUntil else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, let panel = self.panel, self.isVisible else { return }
            panel.makeKeyAndOrderFront(nil)
            if self.state.textEdit == nil { panel.makeFirstResponder(self.textInput) }
        }
        return true
    }

    // MARK: Pinching open and closed (`GestureWatcher`)

    /// Whether the pinch under way opens the grid (else it closes it).
    private var pinchOpening = false
    /// How large the grid is with the fingers at the start of an opening pinch (or the end of a
    /// closing one): it settles to its size as they close.
    static let pinchFarScale: CGFloat = 1.12

    func pinchBegan(opening: Bool) {
        pinchOpening = opening
        if opening {
            show()
            guard isVisible else { return }
            panel?.alphaValue = 0
        }
        state.pinchScale = opening ? Self.pinchFarScale : 1
    }

    /// `progress`: from 0 at the start of the pinch to 1 when it has gone all the way.
    func pinchChanged(progress: CGFloat) {
        guard let panel, panel.isVisible, state.isShown else { return }
        let shown = pinchOpening ? progress : 1 - progress
        panel.alphaValue = shown
        let reduce = Motion.reduced
        state.pinchScale = reduce ? 1 : 1 + (Self.pinchFarScale - 1) * (1 - shown)
    }

    /// Let go: far enough, the grid finishes opening (or closing); not, it goes back.
    func pinchEnded(commit: Bool) {
        guard let panel, panel.isVisible, state.isShown else { return }
        if pinchOpening == commit {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Motion.fade(0.18)
                panel.animator().alphaValue = 1
            }
            withAnimation(Motion.snappy ? nil : .spring(response: 0.3, dampingFraction: 0.8)) { state.pinchScale = 1 }
        } else {
            let reduce = Motion.reduced
            withAnimation(Motion.snappy ? nil : .easeIn(duration: 0.15)) { state.pinchScale = reduce ? 1 : Self.pinchFarScale }
            hide(duration: 0.15)
        }
    }

    // MARK: Files dragged over the grid, tiles dragged off it

    /// A point in the window (AppKit's, from the bottom) in the root view's coordinates.
    private func rootPoint(_ windowPoint: NSPoint) -> CGPoint? {
        guard let host else { return nil }
        let local = host.convert(windowPoint, from: nil)
        let y = host.isFlipped ? local.y : host.bounds.height - local.y
        let origin = state.drag.rootOrigin
        return CGPoint(x: local.x - origin.x, y: y - origin.y)
    }

    func fileDragEntered(_ urls: [URL], at point: NSPoint) -> Bool {
        guard isVisible, state.textEdit == nil, !state.panelUp, !state.drag.active else { return false }
        state.beginFileDrag(urls)
        return fileDragMoved(to: point)
    }

    func fileDragMoved(to point: NSPoint) -> Bool {
        guard isVisible, state.fileDrag != nil, let p = rootPoint(point) else { return false }
        return state.fileDragMoved(to: p)
    }

    func fileDragExited() {
        if state.fileDrag != nil { state.endFileDrag() }
    }

    func dropFiles(at point: NSPoint) -> Bool {
        guard isVisible, let p = rootPoint(point) else { return false }
        return state.dropFiles(at: p)
    }

    /// What the tile dragged off the grid is: an app goes as a link (an alias in Finder, a
    /// tile in the Dock), never copied or moved; a file can be copied too (into a folder, onto
    /// a mail).
    private var draggingOutApp = false

    /// Starts dragging `item` off the grid, which fades out of the way (letting the pointer
    /// through) so the Dock and the windows beneath can take it.
    func dragOut(_ item: GridItem, url: URL) -> Bool {
        guard let host, let panel, let event = NSApp.currentEvent,
              event.type == .leftMouseDragged || event.type == .leftMouseDown else { return false }
        let image: NSImage = {
            if case .app(let a) = item, let icon = IconProvider.shared.cached(a.path) { return icon }
            return NSWorkspace.shared.icon(forFile: url.path)
        }()
        let size = max(48, state.pageIconSize)
        let local = host.convert(event.locationInWindow, from: nil)
        let dragged = NSDraggingItem(pasteboardWriter: url as NSURL)
        dragged.setDraggingFrame(NSRect(x: local.x - size / 2, y: local.y - size / 2, width: size, height: size), contents: image)
        draggingOutApp = item.app != nil
        host.beginDraggingSession(with: [dragged], event: event, source: self)
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.fade(0.2)
            panel.animator().alphaValue = 0
        }
        return true
    }

    /// Whether Quick Look's panel is up, over the grid.
    var isQuickLooking: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// Quick Look on `url` (⌘Y, or Quick Look in an item's menu); again on the same item, or
    /// Space or Esc in it, closes it.
    func toggleQuickLook(_ url: URL) {
        guard let panel, isVisible, let ql = QLPreviewPanel.shared() else { return }
        if isQuickLooking {
            let same = panel.preview.url == url
            ql.orderOut(nil)
            panel.makeKey()
            if same { return }
        }
        panel.preview.url = url
        // Set before it takes key status from the grid, which would otherwise hide.
        quickLookOpening = true
        ql.makeKeyAndOrderFront(nil)
        ql.reloadData()
        quickLookOpening = false
    }

    private var quickLookOpening = false

    /// ⌘ held down alone shows the shortcuts after a moment; anything else pressed hides them.
    private var commandHoldTask: Task<Void, Never>?

    private func commandHoldChanged(alone: Bool) {
        commandHoldTask?.cancel()
        commandHoldTask = nil
        if !alone {
            if state.commandHeld { state.commandHeld = false }
            return
        }
        commandHoldTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled, self.isVisible, self.state.textEdit == nil, !self.state.panelUp,
                  NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return }
            self.state.commandHeld = true
            self.state.noteTip(.holdCommand)
        }
    }

    /// - Parameter origin: where it was asked for, on screen, which the grid comes out of.
    func toggle(from origin: CGPoint? = nil) {
        isVisible ? hide() : show(from: origin)
    }

    /// - Parameter origin: where it was asked for, on screen (the pointer at the shortcut, a hot
    ///   corner, the menu-bar icon): the tiles come out of there. Nil: from the middle.
    func show(from origin: CGPoint? = nil) {
        // An alert or a file panel is waiting for an answer: over it, the grid would take no
        // clicks and hide the question. Bring that forward instead.
        if let modal = NSApp.modalWindow {
            NSApp.activate()
            modal.makeKeyAndOrderFront(nil)
            return
        }
        // Before the first layout the grid is empty: the welcome window is where to choose one.
        if !state.hasGridFile, let welcome = NSApp.windows.first(where: { $0.identifier?.rawValue == "firstRun" && $0.isVisible }) {
            NSApp.activate()
            welcome.makeKeyAndOrderFront(nil)
            return
        }
        let showStart = CACurrentMediaTime()
        let interval = ShowTiming.signposter.beginInterval("Show")
        let mouse = NSEvent.mouseLocation
        screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let panel = makePanelIfNeeded()
        placePanel()
        state.showOrigin = origin.flatMap { localPoint($0, in: panel) }
        state.focusIndex = nil
        arrowedOntoEmptyPage = false
        visibilityGeneration += 1
        // A fade-out still running would otherwise carry on to 0 after this; replace it.
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            panel.animator().alphaValue = 1
        }
        panel.alphaValue = 1
        // Left letting clicks through by a prewarm still finishing.
        panel.ignoresMouseEvents = false
        panel.makeKeyAndOrderFront(nil)
        // Shown again mid-fade, a rename card still open keeps its field's keyboard.
        if state.textEdit == nil { panel.makeFirstResponder(textInput) }
        launchedBehind = nil
        PointerDrift.shared.start(panel)
        state.didShow()
        Sounds.play(.show)
        // The first frame is drawn when this turn of the run loop commits; time it there.
        CATransaction.setCompletionBlock {
            DispatchQueue.main.async {
                ShowTiming.lastMilliseconds = (CACurrentMediaTime() - showStart) * 1000
                ShowTiming.signposter.endInterval("Show", interval)
            }
        }
        // Shown again mid-fade, whose completion now won't run: a save that already ended
        // there is reported here (one still running reports itself, now the grid is shown).
        if let progress = hideProgress, !progress.gone {
            if progress.saved == false { state.reportLastSaveFailure() }
            if progress.saved == true { state.reportLastBackupFailure() }
        }
        hideProgress = nil
    }

    /// A point on screen in the overlay's root coordinates (top left, points), or nil when it's
    /// outside the panel.
    private func localPoint(_ p: CGPoint, in panel: NSPanel) -> CGPoint? {
        guard let content = panel.contentView else { return nil }
        let inWindow = panel.convertPoint(fromScreen: p)
        let local = content.convert(inWindow, from: nil)
        guard content.bounds.insetBy(dx: -2, dy: -2).contains(local) else { return nil }
        let y = content.isFlipped ? local.y : content.bounds.height - local.y
        return CGPoint(x: local.x - state.drag.rootOrigin.x, y: y - state.drag.rootOrigin.y)
    }

    /// A rect in global display points with a top-left origin (Core Graphics') in root
    /// coordinates, for an icon flying to a window (`LaunchFlight`).
    private func rootRect(_ r: CGRect) -> CGRect? {
        guard let panel, panel.isVisible, let content = panel.contentView else { return nil }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let inWindow = panel.convertPoint(fromScreen: NSPoint(x: r.minX, y: top - r.minY))
        let local = content.convert(inWindow, from: nil)
        let y = content.isFlipped ? local.y : content.bounds.height - local.y
        return CGRect(x: local.x - state.drag.rootOrigin.x, y: y - state.drag.rootOrigin.y, width: r.width, height: r.height)
    }

    /// Whether ←/→ moved keyboard focus onto the empty page shown, which has nothing to focus.
    private var arrowedOntoEmptyPage = false

    /// An app opened behind the grid finished launching. Hidden meanwhile (a slow app, then
    /// Esc), it comes forward at once, as it would have at the hide's end.
    func openedBehind(_ app: NSRunningApplication) {
        if state.isShown { return launchedBehind = app }
        guard let progress = hideProgress else { return }
        // Still fading: its end brings it forward.
        if !progress.gone { return launchedBehind = app }
        if progress.deactivate, !otherWindowsShown { Launcher.bringForward(app) }
    }

    /// Whether another of our windows (Settings, an editor) is up, which keeps the focus.
    private var otherWindowsShown: Bool {
        NSApp.windows.contains { $0 !== panel && $0.isVisible && $0.level == .normal && !($0 is NSPanel) }
    }

    /// The last hide's save and fade, while it fades out.
    private var hideProgress: HideProgress?

    /// - Parameter saving: false when the caller has just saved (quitting), so a failure
    ///   isn't reported twice.
    /// - Parameter duration: the fade; longer when an item opens, so its zoom is seen.
    /// `after`: how long the window stays up before its fade starts (a flight still landing).
    func hide(deactivate: Bool = true, saving: Bool = true, duration: TimeInterval = 0.12, after delay: TimeInterval = 0) {
        guard let panel, panel.isVisible else { return }
        if isQuickLooking { QLPreviewPanel.shared().orderOut(nil) }
        // Already fading out: that hide's save and completion stand, or the first save's
        // failure would go unreported. A caller bringing another window forward still keeps
        // the fade from handing focus back.
        if !state.isShown, let progress = hideProgress, !progress.gone {
            if !deactivate { progress.deactivate = false }
            return
        }
        // While it's still visible, which saving the frame checks.
        if frameSaveTask != nil { saveWindowFrame() }
        textInput.discardComposition()
        state.isShown = false
        // Written off the main thread, so the fade doesn't wait for the disk. A failure is told
        // once the panel is gone, whichever ends first: an alert would open behind it.
        let progress = HideProgress()
        progress.deactivate = deactivate
        hideProgress = progress
        if saving {
            state.saveInBackground(reportingFailure: false) { [weak self] saved in
                progress.saved = saved
                // A quick re-show can cancel the fade completion. Report on that new view
                // too, rather than leaving a finished save's warning unreported.
                if progress.gone || self?.state.isShown == true {
                    if saved { self?.state.reportLastBackupFailure() }
                    else { self?.state.reportLastSaveFailure() }
                }
            }
        }
        visibilityGeneration += 1
        let generation = visibilityGeneration
        let duration = Motion.fade(duration)
        let fade = { [weak self] in
            guard let self, self.visibilityGeneration == generation, !self.state.isShown else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = duration
                if duration > 0.12 { ctx.timingFunction = CAMediaTimingFunction(name: .easeIn) }
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.visibilityGeneration == generation, !self.state.isShown else { return }
                    panel.orderOut(nil)
                    PointerDrift.shared.stop()
                    self.state.didHide()
                    progress.gone = true
                    if progress.saved == false { self.state.reportLastSaveFailure() }
                    if progress.saved == true { self.state.reportLastBackupFailure() }
                    // Hand focus back to the previous app unless another of our windows is up, or
                    // to the last app opened behind the grid while it stayed up.
                    let others = self.otherWindowsShown
                    if progress.deactivate, !others, let app = self.launchedBehind {
                        Launcher.bringForward(app)
                    } else if progress.deactivate && NSApp.isActive && !others {
                        NSApp.hide(nil)
                    }
                    self.launchedBehind = nil
                }
            })
        }
        if delay > 0 {
            // A rapid show in between cancels it (`visibilityGeneration`).
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { fade() } }
        } else {
            fade()
        }
    }

    /// Makes the panel and lays its views out once, out of sight, soon after launch: the first
    /// show is then as quick as the rest, rather than building everything while you wait.
    func prewarm() {
        guard panel == nil, state.hasGridFile else { return }
        screen = NSScreen.main
        let panel = makePanelIfNeeded()
        placePanel()
        // Brought in once, invisible and letting clicks through, so the window server has its
        // surfaces ready too: the first time in took as long as everything else together.
        // Not made key: whatever app is in front keeps the keyboard.
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        CATransaction.setCompletionBlock { [weak self] in
            DispatchQueue.main.async {
                // Shown meanwhile (the shortcut pressed straight away), it stays.
                guard let self, let panel = self.panel, !self.state.isShown else {
                    self?.panel?.ignoresMouseEvents = false
                    return
                }
                panel.orderOut(nil)
                panel.ignoresMouseEvents = false
            }
        }
    }

    /// Recreates the panel if the window mode changed.
    func modeChanged() {
        let wasVisible = isVisible
        panel?.orderOut(nil)
        panel = nil
        if wasVisible { show() }
    }

    private func makePanelIfNeeded() -> OverlayPanel {
        let mode = state.prefs.windowMode
        if let panel, panelMode == mode { return panel }
        panel?.orderOut(nil)
        // Non-activating: the panel takes keyboard focus without activating the app, the way
        // launchers do. Activation from a hotkey isn't guaranteed under cooperative activation.
        let style: NSWindow.StyleMask = mode == .window
            ? [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel]
            : [.borderless, .fullSizeContentView, .nonactivatingPanel]
        let p = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: style,
                             backing: .buffered, defer: false)
        p.isFloatingPanel = mode != .window
        p.becomesKeyOnlyIfNeeded = false
        p.hidesOnDeactivate = false
        p.isOpaque = false
        // The SwiftUI content is always dark; menus and visual-effect views follow the window.
        p.appearance = NSAppearance(named: .darkAqua)
        p.backgroundColor = .clear
        p.hasShadow = mode == .window
        p.isReleasedWhenClosed = false
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = false
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.level = switch mode {
        case .fullScreen: NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        case .behindDock: .floating
        case .window: .floating
        }
        p.minSize = NSSize(width: 480, height: 360)
        p.delegate = self
        let root = GridRootView().motionSettings().environment(state)
        let host = NSHostingView(rootView: AnyView(root))
        host.sizingOptions = []
        // The text input view sits beside the SwiftUI content, out of sight. Files dragged
        // over the grid land on the container (`FileDrop.swift`).
        let container = DropContainerView()
        container.controller = self
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        container.addSubview(host)
        container.addSubview(textInput)
        p.contentView = container
        self.host = host
        if mode == .window {
            p.contentView?.wantsLayer = true
            p.contentView?.layer?.cornerRadius = 12
            p.contentView?.layer?.masksToBounds = true
        }
        panel = p
        panelMode = mode
        return p
    }

    /// Set while `placePanel` moves the panel, so the frame it fits to the screen isn't saved
    /// over the person's own (a lower resolution for a while would shrink it for good).
    private var placing = false

    private func placePanel() {
        // After a display change the remembered screen may be gone (or a new object for the
        // same display); match it by ID and fall back to the main screen.
        let id = screen?.displayID
        screen = NSScreen.screens.first { $0.displayID == id } ?? NSScreen.main
        guard let panel, let screen else { return }
        // A save AppKit's own move scheduled (keeping the window on a smaller screen) would store
        // the fitted frame below once its delay ends.
        frameSaveTask?.cancel()
        frameSaveTask = nil
        placing = true
        defer { placing = false }
        showBackground(for: screen)
        switch state.prefs.windowMode {
        case .fullScreen:
            panel.setFrame(screen.frame, display: true)
        case .behindDock:
            panel.setFrame(screen.visibleFrame, display: true)
        case .window:
            let v = screen.visibleFrame
            if var r = savedFrame(for: screen) {
                if v.intersects(r) {
                    // Pulled fully onto the screen (the Dock or a resolution may have changed
                    // since), no smaller than the minimum size.
                    r.size.width = max(panel.minSize.width, min(r.width, v.width))
                    r.size.height = max(panel.minSize.height, min(r.height, v.height))
                    r.origin.x = max(v.minX, min(r.minX, v.maxX - r.width))
                    r.origin.y = max(v.minY, min(r.minY, v.maxY - r.height))
                    panel.setFrame(r, display: true)
                    return
                }
            }
            let size = NSSize(width: v.width * 0.7, height: v.height * 0.75)
            panel.setFrame(NSRect(x: v.midX - size.width / 2, y: v.midY - size.height / 2, width: size.width, height: size.height),
                           display: true)
        }
    }

    /// Points the background (blurred desktop or wallpaper) at `screen`. Only the background
    /// reads it, so nothing else is redrawn, and nothing at all on a show on the same display.
    private func showBackground(for screen: NSScreen) {
        if state.screenID != screen.displayID { state.screenID = screen.displayID }
    }

    // MARK: NSWindowDelegate

    // Saved once a resize or move comes to rest, not at each of its many steps.
    // Not for `placePanel`'s own moves: the save would run once `placing` is over.
    func windowDidResize(_ notification: Notification) {
        if panel?.inLiveResize != true, !placing { scheduleFrameSave() }
    }
    func windowDidEndLiveResize(_ notification: Notification) { saveWindowFrame() }
    func windowDidMove(_ notification: Notification) {
        if !placing { scheduleFrameSave() }
    }

    private func scheduleFrameSave() {
        frameSaveTask?.cancel()
        frameSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.saveWindowFrame()
        }
    }

    /// A window dragged to another display takes that display's background with it.
    func windowDidChangeScreen(_ notification: Notification) {
        guard let current = panel?.screen, current.displayID != screen?.displayID else { return }
        screen = current
        showBackground(for: current)
    }

    /// Runs `alert` above the grid, which stays up behind it and takes the keyboard back after.
    func runAlertOverGrid(_ alert: NSAlert) -> NSApplication.ModalResponse {
        guard let panel, isVisible else { return alert.runModal() }
        alert.window.level = NSWindow.Level(rawValue: panel.level.rawValue + 1)
        alertOverGrid = true
        defer {
            alertOverGrid = false
            if isVisible { panel.makeKey() }
        }
        return alert.runModal()
    }

    /// While `runAlertOverGrid` shows an alert, which takes key status from the panel.
    private var alertOverGrid = false

    /// Clicking another app, or our own Settings, takes key status away: hide like Launchpad.
    /// A rename in progress is cancelled, unless the panel was only briefly not key.
    func windowDidResignKey(_ notification: Notification) {
        guard isVisible, !alertOverGrid else { return }
        // Quick Look's panel, over the grid, has the keys while it's up.
        if quickLookOpening || isQuickLooking { return }
        if keepThroughFocusChange() { return }
        guard state.textEdit != nil else {
            hide(deactivate: false)
            return
        }
        DispatchQueue.main.async { [self] in
            guard isVisible, panel?.isKeyWindow == false else { return }
            state.textEdit = nil
            hide(deactivate: false)
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hide()
        return false
    }

    private func saveWindowFrame() {
        frameSaveTask?.cancel()
        frameSaveTask = nil
        guard !placing, state.prefs.windowMode == .window, let panel, panel.isVisible, let screen = panel.screen else { return }
        var frames = state.prefs.windowFrames
        frames[screen.frameKey] = Self.savedFrame(panel.frame, on: screen.frame)
        Self.prune(&frames)
        if frames != state.prefs.windowFrames { state.prefs.windowFrames = frames }
    }

    /// Marks a frame saved from its display's origin, so it still lands on that display after
    /// the displays are arranged differently. Earlier ones are in global coordinates.
    static let relativePrefix = "rel:"

    /// The frame saved for a display, in global coordinates. One saved under the old
    /// name-and-number key, which changed whenever the display reconnected, moves to the
    /// stable key the first time.
    private func savedFrame(for screen: NSScreen) -> NSRect? {
        var frames = state.prefs.windowFrames
        var saved = frames[screen.frameKey]
        if saved == nil, let old = frames.removeValue(forKey: screen.legacyFrameKey) {
            frames[screen.frameKey] = old
            state.prefs.windowFrames = frames
            saved = old
        }
        return saved.map { Self.frame(saved: $0, on: screen.frame) }
    }

    /// `frame` as saved for the display at `display`: from the display's origin.
    static func savedFrame(_ frame: NSRect, on display: NSRect) -> String {
        relativePrefix + NSStringFromRect(frame.offsetBy(dx: -display.minX, dy: -display.minY))
    }

    /// A saved frame in global coordinates, for the display now at `display`.
    static func frame(saved: String, on display: NSRect) -> NSRect {
        guard saved.hasPrefix(relativePrefix) else { return NSRectFromString(saved) }
        return NSRectFromString(String(saved.dropFirst(relativePrefix.count))).offsetBy(dx: display.minX, dy: display.minY)
    }

    static let maxSavedFrames = 12

    /// Old-format keys of connected displays are superseded. Past the cap, keys of displays
    /// not connected now go, old-format ones first.
    private static func prune(_ frames: inout [String: String]) {
        let screens = NSScreen.screens
        for s in screens where s.frameKey != s.legacyFrameKey && frames[s.frameKey] != nil { frames[s.legacyFrameKey] = nil }
        guard frames.count > maxSavedFrames else { return }
        let connected = Set(screens.map(\.frameKey))
        let stale = frames.keys.filter { !connected.contains($0) }
            .sorted { !NSScreen.isStableFrameKey($0) && NSScreen.isStableFrameKey($1) }
        for key in stale.prefix(frames.count - maxSavedFrames) { frames[key] = nil }
    }

    // MARK: Input

    private func installMonitors() {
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

    private func handleKey(_ event: NSEvent) -> NSEvent? {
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
    private var focusedOrFirstItem: GridItem? {
        if !state.query.isEmpty { return state.searchResults[safe: state.focusIndex ?? 0]?.item }
        return focusedID.flatMap { state.grid.item($0) }
    }

    /// The item with keyboard focus on the page or in the open folder (not search results).
    private var focusedID: UUID? {
        guard state.query.isEmpty, let i = state.focusIndex else { return nil }
        if let f = state.openFolder { return f.items[safe: i]?.id }
        return state.currentItems[safe: i]?.id
    }

    /// Types into the search at its caret. Starting one closes an open folder, remembering it
    /// for `AppState.endSearch()`.
    private static let topRowDigits: [Int: String] = [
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
    private static func latinKey(_ keyCode: UInt16) -> String? {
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

    private func insertIntoSearch(_ text: String) {
        // Text arriving mid-drag would swap the pages under the dragged icon for results.
        guard !text.isEmpty, !state.drag.active else { return }
        if state.query.isEmpty {
            state.folderBeforeSearch = state.openFolderID.map { ($0, state.folderPage) }
            state.openFolderID = nil
        }
        state.searchLine.insert(text)
    }

    /// Edits the search at its caret; emptying it ends the search.
    private func editSearch(_ edit: (inout TextLine) -> Void) {
        var line = state.searchLine
        edit(&line)
        if line.text.isEmpty { state.endSearch() } else { state.searchLine = line }
    }

    /// Clears the search from the keyboard, back to the folder it was started in, if still there.
    private var focusableCount: Int {
        if !state.query.isEmpty { return state.searchResults.count }
        if let f = state.openFolder { return f.items.count }
        return state.currentItems.count
    }

    private func moveFocus(_ code: Int) {
        let count = focusableCount
        let cols = state.grid.columns
        guard count > 0 else {
            // Pages are hidden behind search results, even when there are none.
            guard state.query.isEmpty else { return }
            let before = state.currentPage
            if code == kVK_LeftArrow { state.flipPage(-1) }
            if code == kVK_RightArrow { state.flipPage(1) }
            // Arrowed onto this empty page from an item: carry on to the next page's nearest item.
            let next = focusableCount
            if arrowedOntoEmptyPage, state.openFolder == nil, state.currentPage != before, next > 0 {
                state.focusIndex = code == kVK_LeftArrow ? next - 1 : 0
                arrowedOntoEmptyPage = false
            }
            return
        }
        arrowedOntoEmptyPage = false
        guard let i = state.focusIndex else {
            // First arrow press: ←/→ flip pages, ↑/↓ start focusing.
            switch code {
            case kVK_LeftArrow where state.query.isEmpty && state.openFolder == nil: state.flipPage(-1)
            case kVK_RightArrow where state.query.isEmpty && state.openFolder == nil: state.flipPage(1)
            default: state.focusIndex = 0
            }
            if state.openFolder != nil {
                // Start on the folder page being shown.
                state.focusIndex = min(state.folderPage * FolderLayout.perPage(state.grid), count - 1)
            }
            return
        }
        var next = i
        switch code {
        case kVK_LeftArrow: next = i - 1
        case kVK_RightArrow: next = i + 1
        case kVK_UpArrow: next = i - cols
        case kVK_DownArrow: next = i + cols
        default: break
        }
        let paging = state.openFolder == nil
        if paging && (next < 0 || next >= count) && (code == kVK_LeftArrow || code == kVK_RightArrow) {
            let before = state.query.isEmpty ? state.currentPage : state.searchPage
            state.flipPage(code == kVK_LeftArrow ? -1 : 1)
            let after = state.query.isEmpty ? state.currentPage : state.searchPage
            if after != before {
                let count = state.query.isEmpty ? state.currentItems.count : state.searchResults.count
                // An empty page has nothing to focus, so its own menu (⌃Return) can open; the
                // next arrow carries on from it.
                state.focusIndex = count == 0 ? nil : (code == kVK_LeftArrow ? count - 1 : 0)
                arrowedOntoEmptyPage = count == 0
            }
            return
        }
        if !state.query.isEmpty, code == kVK_UpArrow || code == kVK_DownArrow {
            // Results stand in centred rows of different lengths, the top hit alone on the
            // first: ↑/↓ go to the nearest result across in the row above or below.
            if let target = state.searchLayout.vertical(from: i, by: code == kVK_UpArrow ? -1 : 1) {
                state.focusIndex = target
            }
            return
        }
        if code == kVK_UpArrow || code == kVK_DownArrow {
            // Past the top or bottom row, stay put. ↓ from a row above a short last row
            // lands on the last item.
            if next < 0 || (next >= count && i / cols == (count - 1) / cols) { return }
        }
        state.focusIndex = max(0, min(next, count - 1))
        if state.openFolder != nil, let f = state.focusIndex {
            // Keep the focused app on screen in a folder with several pages.
            let page = f / FolderLayout.perPage(state.grid)
            if page != state.folderPage { state.flipPage(page - state.folderPage) }
        }
    }

    /// ⌥ + arrow in edit mode: moves the focused item one slot, together with the rest of the
    /// selection when it's part of one. ←/→ past either end of a page carry it onto the
    /// neighbouring page (a new one after the last); in an open folder it stays in the folder.
    private func moveFocusedItem(_ code: Int) {
        guard let i = state.focusIndex, let id = focusedID else { return }
        let folder = state.openFolder
        let pool = folder?.itemIDs ?? state.currentItems.map(\.id)
        // Selected items elsewhere stay put: only the ones here move, in their order.
        let ids = state.targets(for: id).filter(pool.contains)
        let lead = ids.firstIndex(of: id) ?? 0
        let rest = pool.count - ids.count
        let cols = state.grid.columns
        let horizontal = code == kVK_LeftArrow || code == kVK_RightArrow
        let step = switch code {
        case kVK_LeftArrow: -1
        case kVK_RightArrow: 1
        case kVK_UpArrow: -cols
        default: cols
        }
        // Where the moved items start among the others, so the focused one lands a step on.
        var at = i - lead + step
        // ↓ from a row above a short last row goes to the end, as plain ↓ moves focus there.
        if code == kVK_DownArrow, at > rest, i / cols < (pool.count - 1) / cols { at = rest }
        if let folder {
            guard at >= 0, at <= rest else { return }
            state.apply { $0.addToFolder(ids, folder: folder.id, at: at) }
        } else if at >= 0, at <= rest {
            let page = state.currentPage
            state.apply { $0.move(ids, toPage: page, at: at) }
        } else if horizontal {
            let page = state.currentPage + step
            // Nothing before the first page; a new page after the last only if one is left behind.
            guard page >= 0, page < state.grid.pages.count || rest > 0 else { return }
            state.apply { g in
                if page >= g.pages.count { g.addPage() }
                let end = g.pages[page].items.count
                g.removingEmptiedPages { $0.move(ids, toPage: page, at: step < 0 ? end : 0) }
            }
        } else {
            return // past the top or bottom row
        }
        // Follow the focused item wherever it went, spills and emptied pages included.
        guard let loc = state.grid.locate(id) else { return }
        if let fi = loc.folderIndex {
            state.focusIndex = fi
            let page = fi / FolderLayout.perPage(state.grid)
            if page != state.folderPage { state.flipPage(page - state.folderPage) }
        } else {
            state.goToPage(loc.page)
            state.focusIndex = loc.index
        }
    }

    /// ⌃Return: the focused item's context menu, as a right-click on it would show; with
    /// nothing focused, the page menu.
    private func showFocusedMenu() {
        guard let i = state.focusIndex else { return showPageMenu() }
        let item: GridItem
        let center: CGPoint
        if !state.query.isEmpty {
            guard let match = state.searchResults[safe: i] else { return }
            item = match.item
            let c = state.searchLayout.center(i), f = state.drag.pagerFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        } else if let folder = state.openFolder {
            guard let member = folder.items[safe: i] else { return }
            item = member.gridItem
            let c = state.iconCenter(i - state.folderPage * FolderLayout.perPage(state.grid), inFolder: true)
            let f = state.drag.folderGridFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        } else {
            guard let found = state.currentItems[safe: i] else { return }
            item = found
            let c = state.iconCenter(i, inFolder: false), f = state.drag.pagerFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        }
        popUp(MenuEntry.item(item, state: state), at: center)
    }

    /// ⇧⌃Return: the ⋯ menu, under its button.
    func showPageMenu() {
        let b = state.drag.menuButtonFrame
        popUp(MenuEntry.page(state: state), at: CGPoint(x: b.minX, y: b.maxY + 4))
    }

    /// Shows a menu at `point`, in root coordinates.
    private func popUp(_ entries: [MenuEntry], at point: CGPoint) {
        guard let host else { return }
        // Root coordinates start below the title bar in Window mode, and run from the top left;
        // the hosting view's may not.
        let origin = state.drag.rootOrigin
        let point = CGPoint(x: point.x + origin.x, y: point.y + origin.y)
        let local = host.isFlipped ? point : NSPoint(x: point.x, y: host.bounds.height - point.y)
        MenuEntry.nsMenu(entries).popUp(positioning: nil, at: local, in: host)
    }

    private func activateFocused() {
        if !state.query.isEmpty {
            // An answer comes before the results: Return copies it, ↓ moves on to them.
            if state.focusIndex == nil, state.searchAnswer != nil { return state.copyAnswer() }
            let results = state.searchResults
            if let match = results[safe: state.focusIndex ?? 0] {
                state.activateResult(match)
            } else if results.isEmpty, let action = state.noResultSuggestions.first {
                // Nothing found: the first suggestion runs with what was typed.
                state.run(action, argument: state.query.trimmingCharacters(in: .whitespaces))
            }
            return
        }
        guard let i = state.focusIndex else { return }
        if let f = state.openFolder {
            if let member = f.items[safe: i] { state.activate(member.gridItem) }
        } else if let item = state.currentItems[safe: i] {
            state.activate(item)
        }
    }

    private func handleScroll(_ event: NSEvent) -> NSEvent? {
        // A swipe that ends where it's no longer followed (a search typed, a rename or a drag
        // begun meanwhile) would leave the page part-way: it goes back.
        let ending = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        // The rename card edits the page it opened on: don't turn pages behind it, nor behind
        // the Keyboard Shortcuts panel, whose own list scrolls.
        guard let panel, event.window === panel, isVisible, !state.drag.active, state.textEdit == nil, !state.panelUp else {
            // The rest of a gesture that was blocked doesn't turn pages once the block lifts.
            if !event.phase.isEmpty { swipeAbandoned = !ending }
            if ending, event.window === panel { settleSwipe() }
            return event
        }
        let searching = !state.query.isEmpty
        let target: SwipeTarget = searching ? .search : state.openFolderID.map { .folder($0) } ?? .grid
        // If a search began during a swipe of the grid, finish that gesture without
        // carrying its accumulated movement into the search results.
        if searching && (state.swipeOffset != 0 || state.folderSwipeOffset != 0) {
            settleSwipe()
            return nil
        }
        let width = max(state.drag.pagerFrame.width, 1)
        if !event.phase.isEmpty || !event.momentumPhase.isEmpty {
            // Trackpad: the pager follows the fingers, then snaps.
            if !event.momentumPhase.isEmpty { return nil }
            if event.phase.contains(.began) {
                scrollAccumulator = 0
                scrollIsVertical = nil
                swipeTarget = target
                swipeAbandoned = false
            } else if swipeAbandoned || (swipeTarget != nil && swipeTarget != target) {
                if !swipeAbandoned { settleSwipe() }
                swipeAbandoned = !ending
                if ending { swipeTarget = nil }
                return nil
            }
            // Up and down turns pages too, as the mouse wheel does: down for the next one.
            if scrollIsVertical == nil, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
                scrollIsVertical = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
            }
            scrollAccumulator += scrollIsVertical == true ? event.scrollingDeltaY : event.scrollingDeltaX
            let inFolder = !searching && state.openFolder != nil
            if inFolder {
                state.folderSwipeOffset = state.swipeOffset(for: scrollAccumulator, width: max(state.drag.folderGridFrame.width, 1))
            } else if !searching {
                state.swipeOffset = state.swipeOffset(for: scrollAccumulator, width: width)
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                let threshold = min(120, (inFolder ? max(state.drag.folderGridFrame.width, 1) : width) * 0.12)
                let flip = event.phase.contains(.cancelled) ? 0
                    : scrollAccumulator < -threshold ? 1 : scrollAccumulator > threshold ? -1 : 0
                if inFolder && flip != 0 {
                    // The folder shows one page at a time: the new one comes in where it is.
                    state.folderSwipeOffset = 0
                    state.flipPage(flip)
                    // A folder opened mid-swipe: the page behind it goes back too.
                    settleSwipe()
                } else {
                    withAnimation(AppState.pageAnimation) {
                        if flip != 0 { state.flipPage(flip) }
                        state.swipeOffset = 0
                        state.folderSwipeOffset = 0
                    }
                }
                scrollAccumulator = 0
                swipeTarget = nil
            }
            return nil
        }
        // Mouse wheel: one page per burst of notches, the first after a pause, so a wheel left
        // spinning freely turns one page, not one every so often while it spins.
        let delta = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        let now = Date()
        defer { lastWheelEvent = now }
        guard abs(delta) > 0.5, now.timeIntervalSince(lastWheelEvent) > Self.wheelPause else { return nil }
        state.flipPage(delta < 0 ? 1 : -1)
        return nil
    }

    /// A pause in mouse-wheel events this long ends a burst.
    static let wheelPause: TimeInterval = 0.25

    /// Puts a part-way swipe back, page and folder.
    private func settleSwipe() {
        scrollAccumulator = 0
        guard state.swipeOffset != 0 || state.folderSwipeOffset != 0 else { return }
        withAnimation(AppState.pageAnimation) {
            state.swipeOffset = 0
            state.folderSwipeOffset = 0
        }
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Holds what an input method is composing in the search, for the search field to show.
@MainActor @Observable
final class SearchComposition {
    static let shared = SearchComposition()
    var marked = ""
    /// The search field's frame in the hosting view (from its top left), for the candidate window.
    @ObservationIgnored var fieldFrame: CGRect = .zero
}

/// An invisible text input client for the search. Keys reach it from the overlay's key
/// monitor through `handle(_:)`, so dead keys and input methods (CJK) compose: marked text
/// is shown in the search field and committed text goes to `onInsert`. Its document is only
/// the marked text, since the search keeps its own text and caret.
@MainActor
final class SearchInputView: NSView, @preconcurrency NSTextInputClient {
    var onInsert: (String) -> Void = { _ in }
    private var markedSelection = NSRange(location: 0, length: 0)
    private var composition: SearchComposition { .shared }

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    /// Interprets a key as text, through the input context. Returns whether it took the key.
    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        if let context = inputContext, context.handleEvent(event) { return true }
        return false
    }

    /// Drops a composition in progress, without inserting it.
    func discardComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        composition.marked = ""
    }

    private static func plain(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        composition.marked = ""
        let text = Self.plain(string)
        // Function keys and control characters aren't text. Foundation's controlCharacters
        // also includes format characters: joiners in Indic text, Persian and emoji are text.
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse
        }) else { return }
        onInsert(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition.marked = Self.plain(string)
        markedSelection = selectedRange
    }

    func unmarkText() {
        let text = composition.marked
        composition.marked = ""
        if !text.isEmpty { onInsert(text) }
    }

    func hasMarkedText() -> Bool { !composition.marked.isEmpty }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: (composition.marked as NSString).length)
            : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        hasMarkedText() ? markedSelection : NSRange(location: 0, length: 0)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let text = composition.marked as NSString
        let r = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard r.length > 0 else { return nil }
        actualRange?.pointee = r
        return NSAttributedString(string: text.substring(with: r))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Below the search field, where the candidate window belongs.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window, let content = window.contentView else { return .zero }
        let f = composition.fieldFrame
        let bottomLeft = content.isFlipped ? NSPoint(x: f.minX, y: f.maxY) : NSPoint(x: f.minX, y: content.bounds.height - f.maxY)
        let inWindow = content.convert(bottomLeft, to: nil)
        return window.convertToScreen(NSRect(x: inWindow.x, y: inWindow.y, width: f.width, height: f.height))
    }

    /// Editing commands (arrows, Return) are the key monitor's; nothing to do here.
    override func doCommand(by selector: Selector) {}
}

/// How a hide is going, for telling a failed save once both the save and the fade are done.
@MainActor private final class HideProgress {
    var saved: Bool?
    var gone = false
    /// Whether the fade's end hands focus back; a later hide during the fade can turn it off.
    var deactivate = true
}

extension OverlayController: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        guard context == .outsideApplication else { return [] }
        return draggingOutApp ? .link : [.copy, .link]
    }

    /// Dropped somewhere: the grid's work is done, as after opening something. Dropped nowhere
    /// (or Esc), it comes back as it was.
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        guard let panel else { return }
        panel.ignoresMouseEvents = false
        if operation.isEmpty {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Motion.fade(0.15)
                panel.animator().alphaValue = 1
            }
            if isVisible { panel.makeKey() }
        } else {
            hide(deactivate: false, duration: 0)
        }
    }
}
