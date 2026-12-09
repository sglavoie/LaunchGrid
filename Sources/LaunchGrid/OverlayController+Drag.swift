import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension OverlayController {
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
    func rootPoint(_ windowPoint: NSPoint) -> CGPoint? {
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

    func commandHoldChanged(alone: Bool) {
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
}
