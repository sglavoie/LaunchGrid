#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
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
}
#endif
