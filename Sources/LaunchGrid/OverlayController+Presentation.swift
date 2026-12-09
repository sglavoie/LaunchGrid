import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension OverlayController {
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
    func localPoint(_ p: CGPoint, in panel: NSPanel) -> CGPoint? {
        guard let content = panel.contentView else { return nil }
        let inWindow = panel.convertPoint(fromScreen: p)
        let local = content.convert(inWindow, from: nil)
        guard content.bounds.insetBy(dx: -2, dy: -2).contains(local) else { return nil }
        let y = content.isFlipped ? local.y : content.bounds.height - local.y
        return CGPoint(x: local.x - state.drag.rootOrigin.x, y: y - state.drag.rootOrigin.y)
    }

    /// A rect in global display points with a top-left origin (Core Graphics') in root
    /// coordinates, for an icon flying to a window (`LaunchFlight`).
    func rootRect(_ r: CGRect) -> CGRect? {
        guard let panel, panel.isVisible, let content = panel.contentView else { return nil }
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let inWindow = panel.convertPoint(fromScreen: NSPoint(x: r.minX, y: top - r.minY))
        let local = content.convert(inWindow, from: nil)
        let y = content.isFlipped ? local.y : content.bounds.height - local.y
        return CGRect(x: local.x - state.drag.rootOrigin.x, y: y - state.drag.rootOrigin.y, width: r.width, height: r.height)
    }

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
    var otherWindowsShown: Bool {
        NSApp.windows.contains { $0 !== panel && $0.isVisible && $0.level == .normal && !($0 is NSPanel) }
    }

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

    func makePanelIfNeeded() -> OverlayPanel {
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

    func placePanel() {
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
    func showBackground(for screen: NSScreen) {
        if state.screenID != screen.displayID { state.screenID = screen.displayID }
    }
}
