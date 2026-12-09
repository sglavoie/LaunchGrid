import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {

    let prefs = Preferences()

    var state: AppState!

    var overlay: OverlayController!

    /// The trackpad pinch and hot corner that open the grid, as set in Settings.
    var gestures: GestureWatcher!

    var statusItem: NSStatusItem?

    /// The menu-bar icon's menu while VoiceOver runs, filled each time it opens.
    lazy var voiceOverMenu: NSMenu = {
        let menu = NSMenu()
        menu.delegate = self
        return menu
    }()

    var voiceOverObservation: NSKeyValueObservation?

    /// Set by the debug scripts to act as if VoiceOver were on.
    var attachesStatusMenu = false

    var watcher: FolderWatcher?

    /// The folders a watcher is being made for, while their real paths are read.
    var watcherPending: [String]?

    var rescanDebounce: Task<Void, Never>?

    var periodicRescan: Timer?

    var windows: [String: NSWindow] = [:]

    lazy var layoutOpenQueue = LayoutOpenQueue(
        open: { [weak self] url, finished in
            guard let self else { finished(); return }
            self.openLayout(url, finished: finished)
        },
        onEmpty: { [weak self] in
            guard let self, !self.state.hasGridFile else { return }
            self.showFirstRun()
        }
    )
}

extension AppDelegate {
    static let showNotification = Notification.Name("com.sglavoie.launchgrid.show")

    /// The menu-bar icon on screen, for the debug scripts.
    var statusButtonScreenFrame: CGRect? {
        guard let button = statusItem?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }

    /// Other running copies of LaunchGrid (same bundle ID), leaving out scratch runs.
    static var otherInstances: [NSRunningApplication] {
        guard let id = Bundle.main.bundleIdentifier else { return [] }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated && !isScratch($0) }
    }

    /// Held for as long as this copy runs; the system lets it go when the process ends,
    /// crashed or not.
    enum InstanceLockResult: Equatable {
        case acquired
        case held
        case unavailable(Int32)
    }

    nonisolated(unsafe) static var instanceLocks: [Int32] = []

    /// Takes the lock beside the layout that only one copy can hold, so two started at the
    /// same moment (the login item and a click) can't both miss the other in `otherInstances`
    /// and both answer the shortcut and save. A per-user lock also covers a data folder that
    /// cannot hold a lock file; every copy takes it, so a permission change cannot split them.
    static func acquireInstanceLock(in folder: URL = storeURL.deletingLastPathComponent(),
                                    fallbackDirectory: URL = FileManager.default.temporaryDirectory) -> InstanceLockResult {
        let path = folder.standardizedFileURL.path
        let digest = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let fallback = fallbackDirectory.appendingPathComponent("LaunchGrid-\(digest).lock")
        let fallbackFD = open(fallback.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fallbackFD >= 0 else { return .unavailable(errno) }
        guard flock(fallbackFD, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fallbackFD)
            return code == EWOULDBLOCK ? .held : .unavailable(code)
        }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent(".instance.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        // A read-only data folder is still usable for loading and exporting its layout.
        // The fallback lock keeps same-user copies from writing it concurrently.
        guard fd >= 0 else {
            NSLog("LaunchGrid: could not open the layout lock at \(folder.path): \(String(cString: strerror(errno))); using the per-user lock")
            instanceLocks.append(fallbackFD)
            return .acquired
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            close(fallbackFD)
            return code == EWOULDBLOCK ? .held : .unavailable(code)
        }
        instanceLocks.append(contentsOf: [fallbackFD, fd])
        return .acquired
    }

    static func isScratch(_ app: NSRunningApplication) -> Bool {
        guard let marker = try? String(contentsOf: scratchMarker(for: app.processIdentifier), encoding: .utf8)
        else { return false }
        // A marker naming another start was left by a crashed run whose pid got reused.
        return isScratchMarker(marker, startedAt: processStart(app.processIdentifier))
    }

    /// A scratch run leaves a marker named after its pid so other copies can tell it apart. It
    /// holds the run's start time, which tells it from a stale one without reading the file's
    /// dates (a required-reason API).
    static func scratchMarker(for pid: pid_t) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LaunchGrid-scratch-\(pid)")
    }

    static func writeScratchMarker() {
        let pid = getpid()
        FileManager.default.createFile(atPath: scratchMarker(for: pid).path,
                                       contents: Data(scratchMarkerContents(startedAt: processStart(pid)).utf8))
    }

    /// When the process with `pid` started, from the kernel. Not `NSRunningApplication.launchDate`,
    /// which is nil for a binary run directly, as a scratch run is.
    nonisolated static func processStart(_ pid: pid_t) -> Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let t = info.kp_proc.p_un.__p_starttime
        return Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000
    }

    nonisolated static func scratchMarkerContents(startedAt start: Double?) -> String {
        start.map { String($0) } ?? ""
    }

    /// Whether `marker` was left by the process that started at `start`; one without a time to
    /// compare counts.
    nonisolated static func isScratchMarker(_ marker: String, startedAt start: Double?) -> Bool {
        guard let start, let written = Double(marker.trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        return abs(written - start) < 0.001
    }

    /// The layout: in a scratch run's own folder, or in Application Support.
    nonisolated static let storeURL = ProcessInfo.processInfo.environment["LAUNCHGRID_DATA_DIR"]
        .map { URL(fileURLWithPath: $0).appendingPathComponent("grid.json") } ?? GridStore.defaultURL
}
