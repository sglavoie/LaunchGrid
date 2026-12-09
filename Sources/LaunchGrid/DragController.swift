import AppKit
import Observation
import SwiftUI
import LaunchGridCore

/// Live state of an item drag (or a background swipe drag).
@MainActor @Observable
final class DragController {
    enum Source: Equatable { case page, folder(UUID) }

    var active = false
    var ids: [UUID] = []
    var primary: GridItem?
    var source: Source = .page
    /// Pointer location in the root coordinate space.
    var location: CGPoint = .zero {
        didSet { if active { sampleTilt() } }
    }
    /// How far the dragged icon leans, in degrees: into the way it's moving, as something held
    /// by its top would, and upright again once it stops (`settleTilt`).
    var tilt: Double = 0
    @ObservationIgnored var lastSample: (point: CGPoint, time: CFTimeInterval)?
    /// From the pointer to the picked-up icon's centre, so the icon stays where it was grabbed.
    var grabOffset: CGSize = .zero
    /// Insertion index among the non-dragged items of the current page (or open folder).
    var gap: Int?
    /// Item the pointer has dwelt on long enough to merge with.
    var mergeTarget: UUID?

    /// A gap move waiting for the pointer to settle, so passing over icons doesn't shuffle them.
    @ObservationIgnored var pendingGap: Int?
    @ObservationIgnored var pendingGapSince = Date()
    @ObservationIgnored var candidate: UUID?
    @ObservationIgnored var candidateSince = Date()
    @ObservationIgnored var edgeSide = 0
    @ObservationIgnored var edgeSince = Date()
    @ObservationIgnored var decided = false
    @ObservationIgnored var gestureStart: CGPoint = .zero
    @ObservationIgnored var panning = false
    /// The page a pan started on: one turned meanwhile (Tab, the wheel) ends the pan.
    @ObservationIgnored var panPage = 0
    /// The open folder's page when the drag started, shown again if it's cancelled.
    @ObservationIgnored var sourceFolderPage = 0
    /// Keyboard focus in the open folder when the drag started: dragging out closes the
    /// folder, which drops it, and a cancel that reopens the folder puts it back.
    @ObservationIgnored var sourceFolderFocus: Int?
    @ObservationIgnored var timer: Timer?
    /// Start of a gesture cancelled while still in progress (Esc, hiding). Its remaining
    /// events are ignored instead of starting a new drag.
    @ObservationIgnored var abandonedStart: CGPoint?

    // Frames reported by views, in root coordinates.
    @ObservationIgnored var pagerFrame: CGRect = .zero
    /// `pagerFrame`'s size, observed, for views sized from it (an open folder): the frame
    /// itself also moves with every swipe, which mustn't redraw them.
    var pagerSize: CGSize = .zero
    @ObservationIgnored var folderPanelFrame: CGRect = .zero
    @ObservationIgnored var folderGridFrame: CGRect = .zero
    @ObservationIgnored var menuButtonFrame: CGRect = .zero
    /// Where root coordinates start in the hosting view: below the title bar in Window mode.
    @ObservationIgnored var rootOrigin: CGPoint = .zero
    /// The overlay's size, for where the background draws back toward (`BackgroundEntrance`).
    @ObservationIgnored var rootSize: CGSize = .zero

    func isDragged(_ id: UUID) -> Bool { active && ids.contains(id) }

    /// The most the icon leans, at a brisk sideways move.
    static let maxTilt: Double = 9

    /// Leans the icon by how fast the pointer moves sideways, smoothed over a few events.
    func sampleTilt() {
        let now = CACurrentMediaTime()
        defer { lastSample = (location, now) }
        guard let last = lastSample, now - last.time > 0.002, now - last.time < 0.25 else { return }
        let speed = Double(location.x - last.point.x) / (now - last.time)
        let target = max(-Self.maxTilt, min(Self.maxTilt, speed / 140))
        let next = tilt * 0.65 + target * 0.35
        if abs(next - tilt) > 0.05 { tilt = next }
    }

    /// Back upright once the pointer has rested a moment (from the drag's timer).
    func settleTilt() {
        guard tilt != 0, let last = lastSample, CACurrentMediaTime() - last.time > 0.08 else { return }
        tilt = 0
    }

    /// Centre of the dragged icon. Drop targets are found under it rather than under the
    /// pointer, so what lands is what the icon covers.
    var iconCenter: CGPoint { CGPoint(x: location.x + grabOffset.width, y: location.y + grabOffset.height) }

    /// Cancels the drag; the rest of the gesture in progress, if any, is ignored.
    func cancel() {
        if decided { abandonedStart = gestureStart }
        reset()
    }

    /// Clears all drag state once a gesture has ended.
    func reset() {
        timer?.invalidate()
        timer = nil
        active = false
        ids = []
        primary = nil
        grabOffset = .zero
        gap = nil
        pendingGap = nil
        mergeTarget = nil
        candidate = nil
        decided = false
        panning = false
        edgeSide = 0
        tilt = 0
        lastSample = nil
    }
}

let debugDrag = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DRAG"] != nil
