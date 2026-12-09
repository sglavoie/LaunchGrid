import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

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
