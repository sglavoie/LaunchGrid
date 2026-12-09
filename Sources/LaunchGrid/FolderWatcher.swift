import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - File system watching

/// FSEvents on the application folders, coalescing bursts into one callback.
/// Callbacks arrive on the main queue only.
final class FolderWatcher: @unchecked Sendable {
    /// A dropped event or wrapped event ID means changes may have happened anywhere under
    /// the watched roots. Its reported path can be deep inside a bundle, where ordinary
    /// changes are ignored, so these flags must take precedence over path filtering.
    static func shouldRescan(_ paths: [String], flags: [FSEventStreamEventFlags], roots: [String]) -> Bool {
        let lostHistory = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped
            | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagEventIdsWrapped)
        return paths.isEmpty || flags.contains { $0 & lostHistory != 0 }
            || paths.contains { isRelevant($0, roots: roots) }
    }

    /// Whether a change in directory `path` can matter to a scan. Apps and updaters write deep
    /// inside bundles (caches, frameworks); only a bundle's top level and its `Contents`
    /// (where an update rewrites Info.plist) are worth a rescan. Under one of `roots`, neither
    /// are hidden folders nor ones deeper than the scan reads (`maxDepth`), so a busy extra
    /// folder (Downloads, a project with `.git`) doesn't rescan at every write.
    static func isRelevant(_ path: String, roots: [String] = [], maxDepth: Int = 3) -> Bool {
        let parts = path.split(separator: "/")
        let root = roots.map { $0.split(separator: "/") }
            .filter { $0.count <= parts.count && parts.starts(with: $0) }
            .max { $0.count < $1.count }
        // A root can itself be inside a bundle (Xcode.app/Contents/Applications): only a bundle
        // below it counts.
        let bundle = parts[(root?.count ?? 0)...].firstIndex(where: { $0.lowercased().hasSuffix(".app") })
        if let root {
            // The folders between the root and the change (or the bundle it is in).
            let below = parts[root.count..<(bundle ?? parts.count)]
            if below.contains(where: { $0.hasPrefix(".") }) || below.count >= maxDepth { return false }
        }
        guard let bundle else { return true }
        let inside = parts.count - bundle - 1
        return inside == 0 || (inside == 1 && parts[bundle + 1] == "Contents")
    }

    /// `paths` with symlinks resolved too. On a volume that has stopped answering this can
    /// take a while, so it's read off the main thread.
    nonisolated static func resolve(_ paths: [String]) -> [String] {
        paths + paths.compactMap { path in
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            let s = String(cString: real)
            return s == path ? nil : s
        }
    }

    var stream: FSEventStreamRef?
    let onChange: @MainActor () -> Void
    /// The folders being watched. One that doesn't exist yet is watched too: with
    /// `kFSEventStreamCreateFlagWatchRoot`, creating it (a first app in ~/Applications, a
    /// volume mounting) is an event, and so is what lands in it afterwards.
    let paths: [String]
    /// `paths` as given and with symlinks resolved, as FSEvents reports them (/private/tmp for /tmp).
    let realPaths: [String]

    /// `realPaths` from `resolve(paths)`, read off the main thread: without it they are read here.
    init(paths: [String], realPaths: [String]? = nil, latency: TimeInterval = 2.0, onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
        self.paths = paths
        self.realPaths = realPaths ?? Self.resolve(paths)
        guard !paths.isEmpty else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let flags = Array(UnsafeBufferPointer(start: eventFlags, count: Int(count)))
            guard FolderWatcher.shouldRescan(paths, flags: flags, roots: watcher.realPaths) else { return }
            MainActor.assumeIsolated { watcher.onChange() }
        }
        stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency,
                                     FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes))
        guard let stream else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}
