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

    let state: AppState

    var panel: OverlayPanel?

    var panelMode: WindowMode?

    var host: NSHostingView<AnyView>?

    /// First responder while the panel is up, so input methods compose into the search.
    let textInput = SearchInputView()

    var monitors: [Any] = []

    /// The display the panel and its background belong to.
    var screen: NSScreen?

    var scrollAccumulator: CGFloat = 0

    /// Whether the trackpad gesture under way goes up and down, taken from its first movement
    /// so a slightly slanted swipe doesn't switch axis halfway.
    var scrollIsVertical: Bool?

    var swipeTarget: SwipeTarget?

    var swipeAbandoned = false

    /// When the last mouse-wheel event came, to tell one burst of them from the next.
    var lastWheelEvent = Date.distantPast

    /// Bumped by every show and hide, so a fade-out that was overtaken doesn't order the panel out.
    var visibilityGeneration = 0

    /// The last app opened behind the grid while it stayed up ("Hide after opening an app"
    /// off), brought forward when the grid hides.
    var launchedBehind: NSRunningApplication?

    /// A window frame waiting to be saved once a move stops.
    var frameSaveTask: Task<Void, Never>?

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
    var focusGraceUntil = Date.distantPast

    // MARK: Pinching open and closed (`GestureWatcher`)

    /// Whether the pinch under way opens the grid (else it closes it).
    var pinchOpening = false

    /// What the tile dragged off the grid is: an app goes as a link (an alias in Finder, a
    /// tile in the Dock), never copied or moved; a file can be copied too (into a folder, onto
    /// a mail).
    var draggingOutApp = false

    var quickLookOpening = false

    /// ⌘ held down alone shows the shortcuts after a moment; anything else pressed hides them.
    var commandHoldTask: Task<Void, Never>?

    /// Whether ←/→ moved keyboard focus onto the empty page shown, which has nothing to focus.
    var arrowedOntoEmptyPage = false

    /// The last hide's save and fade, while it fades out.
    var hideProgress: HideProgress?

    /// Set while `placePanel` moves the panel, so the frame it fits to the screen isn't saved
    /// over the person's own (a lower resolution for a while would shrink it for good).
    var placing = false

    /// While `runAlertOverGrid` shows an alert, which takes key status from the panel.
    var alertOverGrid = false
}

extension OverlayController {
    /// What a trackpad swipe began on. When that changes mid-gesture (a folder closed with Esc,
    /// a search typed), the rest of the gesture is dropped rather than turning another pager.
    enum SwipeTarget: Equatable { case grid, folder(UUID), search }

    var isVisible: Bool { panel?.isVisible == true && state.isShown }

    var window: NSWindow? { panel }

    /// Within the grace period: takes the keyboard back shortly, and returns true.
    func keepThroughFocusChange() -> Bool {
        guard Date() < focusGraceUntil else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, let panel = self.panel, self.isVisible else { return }
            panel.makeKeyAndOrderFront(nil)
            if self.state.textEdit == nil { panel.makeFirstResponder(self.textInput) }
        }
        return true
    }
}
