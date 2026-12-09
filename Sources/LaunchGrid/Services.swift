import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - Disk

/// Blocking file-system work, run on a dispatch queue rather than Swift's few shared threads:
/// a read stalled on a volume that stopped answering holds a thread there, so launches, scans
/// and everything else async keep going.
enum Disk {
    static func run<T: Sendable>(on queue: DispatchQueue = .global(qos: .userInitiated),
                                 _ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }
}

// MARK: - Launching

enum Launcher {
    struct NotFound: LocalizedError {
        var errorDescription: String? { String(localized: "The app is no longer on this Mac.") }
    }

    struct VolumeNotMounted: LocalizedError {
        var volume: String
        var errorDescription: String? { String(localized: "It's on “\(volume)”, which isn't connected.") }
    }

    /// Opens the app at its stored path, falling back to its bundle ID when it's gone from
    /// there. Returns the path that was actually launched, and the app running from it.
    /// - Parameter activates: false opens it behind the grid, which stays up to open more.
    @MainActor
    static func launch(_ app: AppRef, activates: Bool = true, knownPaths: Set<String> = [],
                       excludedPaths: Set<String> = [], otherTilePaths: Set<String> = []) async throws
        -> (path: String, running: NSRunningApplication) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        // Looked at off the main thread, so a stalled volume doesn't hang the app.
        let path = app.path
        let (exists, unmounted) = await Disk.run {
            (FileManager.default.fileExists(atPath: path), Volume.unmountedVolume(for: path))
        }
        // The app is still there and failed to open (damaged, refused by Gatekeeper, cancelled):
        // that's the answer, not a reason to open another copy with its bundle ID.
        if exists {
            return (app.path, try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.path), configuration: config))
        }
        // An app on a volume that isn't mounted hasn't gone anywhere: say so, rather than open
        // another copy with its bundle ID (Xcode for Xcode-beta).
        if let volume = unmounted { throw VolumeNotMounted(volume: volume) }
        // Retry elsewhere only if Launch Services knows a stable copy. A copy on an
        // unfamiliar external volume may be from a mounted installer disk image.
        if let id = app.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id),
           url.path != app.path {
            let candidate = url.path
            let reject = await Disk.run {
                shouldRejectFallback(candidate, from: app.path, knownPaths: knownPaths,
                                     excludedPaths: excludedPaths, otherTilePaths: otherTilePaths)
            }
            if !reject {
                return (candidate, try await NSWorkspace.shared.openApplication(at: url, configuration: config))
            }
        }
        throw NotFound()
    }

    /// Brings an app opened behind the grid to the front. Through Launch Services, as opening
    /// it again: an inactive app asking another to activate may be refused.
    @MainActor
    static func bringForward(_ app: NSRunningApplication) {
        guard !app.isTerminated, let url = app.bundleURL else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if let error { NSLog("LaunchGrid: could not bring \(url.path) forward: \(error)") }
        }
    }

    /// Whether `path` is inside a Trash: the home one (~/.Trash) or a volume's (.Trashes).
    nonisolated static func isInTrash(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return [url.pathComponents, url.resolvingSymlinksInPath().pathComponents]
            .contains { $0.contains { $0 == ".Trash" || $0 == ".Trashes" } }
    }

    /// Launch Services can point at a quarantine copy or an app on an installer disk
    /// image. A known local copy existed before this launch, so it isn't evidence that
    /// the missing tile moved there. External copies need to be known to be intentional.
    nonisolated static func shouldRejectFallback(_ path: String, from originalPath: String? = nil,
                                                 knownPaths: Set<String> = [], excludedPaths: Set<String> = [],
                                                 otherTilePaths: Set<String> = []) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = url.resolvingSymlinksInPath()
        let spellings = [url, resolved]
        if isInTrash(path) || spellings.contains(where: { $0.pathComponents.contains("AppTranslocation") }) { return true }
        // Bundle IDs are shared by copies (Xcode and Xcode-beta). A missing tile must not
        // launch a copy already represented by another tile, including through a symlink.
        func matches(_ other: String) -> Bool {
            let known = URL(fileURLWithPath: other).standardizedFileURL
            return spellings.contains(where: { $0.path == known.path })
                || known.resolvingSymlinksInPath().path == resolved.path
        }
        if otherTilePaths.contains(where: matches) || excludedPaths.contains(where: matches) { return true }
        // Launch Services does not tell a moved app from another copy with the same ID.
        // Accept a move with the same bundle filename; a different name needs a scan to
        // establish that it belongs to this tile.
        if let originalPath,
           URL(fileURLWithPath: originalPath).lastPathComponent != url.lastPathComponent { return true }
        let onExternalVolume = spellings.contains { parts in
            let components = parts.pathComponents
            return components.count > 2 && components[0] == "/" && components[1] == "Volumes"
        }
        let knownCopy = knownPaths.contains(where: matches)
        return onExternalVolume ? !knownCopy : knownCopy
    }

    /// Whether the person cancelled the launch (e.g. in Gatekeeper's "downloaded from the
    /// Internet" prompt): nothing to report.
    nonisolated static func isUserCancel(_ error: Error) -> Bool {
        var next: NSError? = error as NSError
        while let e = next {
            if e.domain == NSCocoaErrorDomain && e.code == NSUserCancelledError { return true }
            if e.domain == NSOSStatusErrorDomain && e.code == Int(userCanceledErr) { return true }
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }
}

enum Volume: Sendable {
    /// The name of the volume holding `path` when that volume isn't mounted. Only paths
    /// under /Volumes can be on one that isn't.
    /// `mounted`, the names of mounted volumes when already known, saves looking.
    static func unmountedVolume(for path: String, mounted: Set<String>? = nil) -> String? {
        let parts = (path as NSString).pathComponents
        guard parts.count > 2, parts[0] == "/", parts[1] == "Volumes" else { return nil }
        // An unmounted disk can leave its mount-point directory behind. Its existence
        // does not mean the volume is available; when the mount list is unavailable,
        // treat the volume as unmounted so its tiles are kept and no other copy opens.
        return (mounted ?? mountedNames())?.contains(parts[2]) == true ? nil : parts[2]
    }

    /// Names of volumes actually mounted. Listing /Volumes also includes directories left
    /// behind by ejected disks, so only the system's mount list can establish this.
    static func mountedNames() -> Set<String>? {
        let fm = FileManager.default
        return mountedNames(from: fm.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey], options: [])) {
            try? $0.resourceValues(forKeys: [.volumeNameKey]).volumeName
        }
    }

    static func mountedNames(from urls: [URL]?, rootName: (URL) -> String?) -> Set<String>? {
        guard let urls else { return nil }
        var names = Set(urls.map { ($0.path as NSString).pathComponents }
            .filter { $0.count == 3 && $0[1] == "Volumes" }
            .map { $0[2] })
        // The startup disk is mounted at /, and in /Volumes only as a link to it.
        if let root = urls.first(where: { $0.path == "/" }), let name = rootName(root) {
            names.insert(name)
        }
        return names
    }
}
