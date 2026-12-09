import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension OverlayController {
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

    func scheduleFrameSave() {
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

    func saveWindowFrame() {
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
    func savedFrame(for screen: NSScreen) -> NSRect? {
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
    static func prune(_ frames: inout [String: String]) {
        let screens = NSScreen.screens
        for s in screens where s.frameKey != s.legacyFrameKey && frames[s.frameKey] != nil { frames[s.legacyFrameKey] = nil }
        guard frames.count > maxSavedFrames else { return }
        let connected = Set(screens.map(\.frameKey))
        let stale = frames.keys.filter { !connected.contains($0) }
            .sorted { !NSScreen.isStableFrameKey($0) && NSScreen.isStableFrameKey($1) }
        for key in stale.prefix(frames.count - maxSavedFrames) { frames[key] = nil }
    }
}
