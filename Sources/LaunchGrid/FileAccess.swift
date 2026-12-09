import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - Sandbox file access

/// Keeps access, across launches, to what the person picked in a panel: extra scan folders,
/// a custom background picture and apps added from elsewhere. Only the sandboxed (Mac App
/// Store) build needs it; in the other, every call does nothing.
@MainActor
enum FileAccess {
    /// What the sandbox calls do. Tests, which run outside the sandbox, swap in their own.
    @MainActor struct Backend {
        var isActive: () -> Bool
        var defaults: () -> UserDefaults
        var bookmark: (URL) -> Data?
        /// Resolves a bookmark and starts using it: nil when it can't be resolved or used.
        var open: (Data) -> (url: URL, stale: Bool)?
        var close: (URL) -> Void
        /// `open`, safe to call off the main thread, where the system's calls go: resolving a
        /// bookmark to a volume that has stopped answering would otherwise hang the app. Without
        /// it (the tests), bookmarks are resolved on the main thread.
        var openOffMain: (@Sendable (Data) -> Opened?)?

        static var system: Backend { Backend(
            isActive: { Sandbox.isActive },
            defaults: { Preferences.appDefaults },
            bookmark: { url in
                try? url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                      includingResourceValuesForKeys: nil, relativeTo: nil)
            },
            open: { data in
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutMounting], bookmarkDataIsStale: &stale),
                      url.startAccessingSecurityScopedResource() else { return nil }
                return (url, stale)
            },
            close: { $0.stopAccessingSecurityScopedResource() },
            openOffMain: { data in
                var stale = false
                guard let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutMounting], bookmarkDataIsStale: &stale),
                      url.startAccessingSecurityScopedResource() else { return nil }
                return Opened(url: url, stale: stale)
            }
        ) }
    }

    /// A bookmark resolved and started, and whether it should be made again.
    struct Opened: Sendable {
        var url: URL
        var stale: Bool
    }

    static var backend = Backend.system
    static let key = "bookmarks"
    static let actionKey = "actionBookmarks"
    /// Bookmarked items in use, by the path they were picked at (or have moved to since).
    static var granted: [String: URL] = [:]
    /// Called when an item just picked couldn't be bookmarked: access to it ends when
    /// LaunchGrid quits.
    static var onBookmarkFailure: (URL) -> Void = { _ in }

    /// The paths the grid uses now, in its undo and redo history too (`AppState.pathsInUse`).
    /// A setting let go of keeps its bookmark while one of them names it: a loaded action can
    /// open a scan folder or show the background without having been picked in the editor.
    static var pathsInUse: () -> Set<String> = { [] }
    /// The part of `pathsInUse` that actions use (`AppState.actionPathsInUse`): one of them
    /// inside a setting's folder keeps that folder's bookmark too, where a grid app doesn't.
    static var actionPathsInUse: () -> Set<String> = { [] }

    /// Whether access to `path` is held, including after a bookmark was reopened.
    static func isGranted(_ path: String) -> Bool { granted[path] != nil }

    /// Ends the access held and goes back to the system's calls, for the tests.
    static func reset() {
        for url in granted.values { backend.close(url) }
        granted = [:]
        backend = .system
        pathsInUse = { [] }
        actionPathsInUse = { [] }
    }

    static var saved: [String: Data] {
        get { backend.defaults().dictionary(forKey: key) as? [String: Data] ?? [:] }
        set { backend.defaults().set(newValue, forKey: key) }
    }

    /// The bookmarked paths that were picked for actions (a file to open, the app to open it
    /// with, its picture). Unlike folders and pictures, which go when their setting changes,
    /// these go when no action uses them any longer, like apps added with Browse. A path that
    /// is both stays until neither the setting nor any action needs it (`releaseSetting`).
    static var actionPaths: Set<String> {
        get { Set(backend.defaults().stringArray(forKey: actionKey) ?? []) }
        set { backend.defaults().set(newValue.sorted(), forKey: actionKey) }
    }

    /// The URL to open `path` through: the bookmark's, whose access is in use, when there is one.
    static func url(for path: String) -> URL {
        granted[path] ?? URL(fileURLWithPath: path)
    }

    /// Whether `path` has a saved bookmark that isn't in use yet (it didn't resolve at launch,
    /// e.g. on a volume that wasn't mounted): `restore` may open it now.
    static func hasPendingBookmark(_ path: String) -> Bool {
        backend.isActive() && granted[path] == nil && saved[path] != nil
    }

    /// Starts using the saved bookmarks not yet in use. At launch, and when a volume mounts:
    /// a bookmark to an unmounted volume only resolves once it's back. An item renamed or
    /// moved since it was picked is followed: its bookmark and the setting naming it (an extra
    /// folder, the background picture) take its new path. Returns the moves, old path to new,
    /// for the grid to follow apps added with Browse.
    @discardableResult
    static func restore(prefs: Preferences) -> [String: String] {
        guard backend.isActive() else { return [:] }
        let opened = pending.compactMapValues { backend.open($0).map { Opened(url: $0.url, stale: $0.stale) } }
        return use(opened, prefs: prefs)
    }

    /// `restore`, resolving the bookmarks off the main thread.
    static func restoreInBackground(prefs: Preferences) async -> [String: String] {
        guard backend.isActive() else { return [:] }
        guard let open = backend.openOffMain else { return restore(prefs: prefs) }
        let pending = pending
        let opened = await Disk.run { pending.compactMapValues(open) }
        return use(opened, prefs: prefs)
    }

    /// The saved bookmarks not in use.
    static var pending: [String: Data] { saved.filter { granted[$0.key] == nil } }

    /// Starts using the bookmarks `opened`, by the path each was saved under, as `restore` does.
    static func use(_ opened: [String: Opened], prefs: Preferences) -> [String: String] {
        let original = saved
        var saved = original
        var moves: [String: String] = [:]
        let usable = opened.filter { path, opened in
            // Taken into use meanwhile (resolved twice), or forgotten while it was resolved.
            guard granted[path] == nil, original[path] != nil else {
                backend.close(opened.url)
                return false
            }
            let now = opened.url.standardizedFileURL.path
            // Not into the Trash: that's on its way out, and the setting is better left as it was.
            if now != URL(fileURLWithPath: path).standardizedFileURL.path, !Launcher.isInTrash(now) {
                moves[path] = now
            }
            return true
        }
        // Vacate every old path before assigning destinations. Otherwise A → B followed by
        // B → C (or B → A) mistakes B's moving bookmark for an existing bookmark of A.
        for path in moves.keys { saved[path] = nil }
        for (path, opened) in usable {
            let (url, stale) = (opened.url, opened.stale)
            if let now = moves[path] {
                // An older bookmark at the destination may no longer open. Keep the
                // working access from this moved item unless that destination already
                // has access, or its own bookmark was opened in this restore pass.
                if saved[now] == nil || (granted[now] == nil && usable[now] == nil) {
                    saved[now] = backend.bookmark(url) ?? original[path]
                    granted[now] = url
                } else {
                    // Picked again at its new place: that bookmark has its own access.
                    backend.close(url)
                }
                NSLog("LaunchGrid: \(path) moved to \(now); following it")
                continue
            }
            granted[path] = url
            if stale, let fresh = backend.bookmark(url) { saved[path] = fresh }
        }
        self.saved = saved
        migrate(prefs, moves: moves)
        // A file picked for an action stays one at its new place; the action follows it too.
        let actions = actionPaths
        if !moves.isEmpty, !actions.isDisjoint(with: moves.keys) {
            actionPaths = Set(actions.map { moves[$0] ?? $0 })
        }
        return moves
    }

    /// Resolves the bookmark kept for `path` again, after it was seen to move while in use
    /// (launching it opened a copy elsewhere): access held for the old path doesn't follow
    /// the move, and the bookmark must be filed under the new path, or the next save forgets
    /// it as no longer used. Returns the moves found, as `restore` does.
    static func follow(_ path: String, prefs: Preferences) -> [String: String] {
        guard backend.isActive(), let url = granted.removeValue(forKey: path) else { return [:] }
        backend.close(url)
        return restore(prefs: prefs)
    }

    /// `follow`, resolving the bookmarks off the main thread.
    static func followInBackground(_ path: String, prefs: Preferences) async -> [String: String] {
        guard backend.isActive(), let url = granted.removeValue(forKey: path) else { return [:] }
        backend.close(url)
        return await restoreInBackground(prefs: prefs)
    }

    /// Ends the access held to items on volumes no longer mounted (`mounted`, the names in
    /// /Volumes): it lapsed with the volume. When the volume comes back, `restore` resolves
    /// their bookmarks again, and follows them if it mounts under another name ("Ext 1").
    static func releaseUnmounted(mounted: Set<String>?) {
        guard backend.isActive() else { return }
        for path in granted.keys where Volume.unmountedVolume(for: path, mounted: mounted) != nil {
            if let url = granted.removeValue(forKey: path) { backend.close(url) }
        }
    }

    /// Whether `path` would be followed through a bookmark resolved off the main thread.
    static func followsInBackground(_ path: String) -> Bool {
        backend.isActive() && backend.openOffMain != nil && granted[path] != nil
    }

    /// App bookmarks are included even after an earlier reopen failed, so the next scan can
    /// retry them. A missing path alone cannot distinguish a deleted app from lost sandbox
    /// access. Nil when bookmarks are resolved on the main thread instead.
    static var bookmarksInUse: (bookmarks: [String: Data], open: @Sendable (Data) -> Opened?)? {
        guard backend.isActive(), let open = backend.openOffMain else { return nil }
        return (saved.filter { granted[$0.key] != nil || ($0.key as NSString).pathExtension.lowercased() == "app" }, open)
    }

    /// Apps whose saved bookmark has not granted access. Their missing disk result is
    /// inconclusive, so reconciliation must keep their tiles until access is retried.
    static var unresolvedAppPaths: Set<String> {
        guard backend.isActive() else { return [] }
        return Set(saved.keys.filter {
            ($0 as NSString).pathExtension.lowercased() == "app" && granted[$0] == nil
        })
    }

    /// `follow` for each of `paths`, apps a scan found gone, that has a bookmark in use: one
    /// added with Browse and moved while LaunchGrid ran is followed rather than pruned.
    /// `reopened` holds their bookmarks as a scan resolved them again (`bookmarksInUse`).
    static func followVanished(_ paths: some Sequence<String>, prefs: Preferences, reopened: [String: Opened]? = nil) -> [String: String] {
        guard backend.isActive() else { return [:] }
        let paths = Set(paths)
        guard let reopened else {
            let pendingToRetry = paths.contains { saved[$0] != nil && granted[$0] == nil }
            var moves: [String: String] = [:]
            for path in paths where granted[path] != nil {
                moves.merge(follow(path, prefs: prefs)) { found, _ in found }
            }
            if pendingToRetry { moves.merge(restore(prefs: prefs)) { found, _ in found } }
            return moves
        }
        var followed: [String: Opened] = [:]
        for path in paths {
            if let url = granted.removeValue(forKey: path) { backend.close(url) }
            if saved[path] != nil { followed[path] = reopened[path] }
        }
        // Resolved for apps that weren't gone after all, or no longer in use: not needed.
        for (path, opened) in reopened where followed[path] == nil { backend.close(opened.url) }
        return use(followed, prefs: prefs)
    }

    /// Points the settings naming `old` (an extra scan folder, the background picture) at `new`.
    static func migrate(_ prefs: Preferences, from old: String, to new: String) {
        migrate(prefs, moves: [old: new])
    }

    /// All paths refer to the same snapshot: a setting follows its own item once, even when
    /// that item's destination is another item's old path.
    static func migrate(_ prefs: Preferences, moves: [String: String]) {
        var folders = prefs.extraFolders.map { moves[$0] ?? $0 }
        if folders != prefs.extraFolders {
            var seen = Set<String>()
            folders = folders.filter { seen.insert($0).inserted }
            prefs.extraFolders = folders
        }
        if let old = prefs.customImagePath, let new = moves[old] { prefs.customImagePath = new }
    }

    /// Remembers an item just picked in a panel. False, after telling `onBookmarkFailure`,
    /// when a bookmark couldn't be made or opened. A made bookmark remains saved so a later
    /// restore can retry a temporarily unavailable item.
    @discardableResult
    static func remember(_ url: URL) -> Bool {
        guard backend.isActive(), granted[url.path] == nil else { return true }
        guard let data = backend.bookmark(url) else {
            NSLog("LaunchGrid: could not bookmark \(url.path); access ends when LaunchGrid quits")
            onBookmarkFailure(url)
            return false
        }
        saved[url.path] = data
        // Through the bookmark just made: the URL can be one built from a path (an app picked
        // with Browse), whose own access can't be started, and then a move while LaunchGrid
        // runs couldn't be followed.
        guard let (scoped, _) = backend.open(data) else {
            NSLog("LaunchGrid: could not open the bookmark for \(url.path); will retry later")
            onBookmarkFailure(url)
            return false
        }
        granted[url.path] = scoped
        return true
    }

    /// A newly picked folder or app may be kept when its bookmark was made but could not
    /// be opened yet: the next restore retries it. A pick without a bookmark cannot last.
    static func rememberForSelection(_ url: URL) -> Bool {
        remember(url) || saved[url.path] != nil
    }

    /// Remembers a file (or the app to open it with) picked for an action, as `remember`
    /// does. `forgetUnused` lets it go once no action uses it.
    @discardableResult
    static func rememberForAction(_ url: URL) -> Bool {
        guard backend.isActive() else { return true }
        let kept = remember(url) || saved[url.path] != nil
        if kept { actionPaths.insert(url.path) }
        return kept
    }

    static func forget(_ path: String) {
        guard backend.isActive() else { return }
        if let url = granted.removeValue(forKey: path) { backend.close(url) }
        saved[path] = nil
        actionPaths.remove(path)
    }

    /// Lets go of the bookmark of `path` now that a setting (an extra folder, the background
    /// picture) no longer names it, unless something else still owns it: an action's file,
    /// app or picture, which `forgetUnused` releases once no action (in the undo and redo
    /// history too) uses it, or another setting.
    static func releaseSetting(_ path: String, prefs: Preferences) {
        guard backend.isActive(), !actionPaths.contains(path),
              !prefs.extraFolders.contains(path), prefs.customImagePath != path else { return }
        // Still used, or an action uses something inside it: it becomes the action's, for
        // `forgetUnused` to release later.
        if saved[path] != nil, isUsed(path, exactly: pathsInUse(), inside: actionPathsInUse()) {
            actionPaths.insert(path)
            return
        }
        forget(path)
    }

    /// Forgets the bookmarks of apps added with Browse and of files picked for actions that
    /// aren't in `inUse`. A path a setting names too (an extra folder, the background picture)
    /// keeps its bookmark: that setting still needs it. `actionsInUse`, the paths in `inUse`
    /// that actions use, also keep the folder they are inside.
    static func forgetUnused(notIn inUse: Set<String>, actionsInUse: Set<String> = [], prefs: Preferences) {
        guard backend.isActive() else { return }
        let settings = Set(prefs.extraFolders).union(prefs.customImagePath.map { [$0] } ?? [])
        // Apps that are an action's are released below, by what actions still use: a settings
        // folder ending in .app that an action uses something inside is one of them.
        forgetApps(notIn: inUse.union(settings).union(actionPaths))
        // A setting's bookmark an action also uses, itself or a file, app or picture inside a
        // folder, is the action's too, so it outlives the setting. Only bookmarks already saved:
        // an imported path gets no access this way.
        let shared = settings.filter { saved[$0] != nil && isUsed($0, exactly: inUse, inside: actionsInUse) }
        if !shared.isSubset(of: actionPaths) { actionPaths.formUnion(shared) }
        let unused = actionPaths.filter { !isUsed($0, exactly: inUse, inside: actionsInUse) }
        guard !unused.isEmpty else { return }
        for path in unused.subtracting(settings) { forget(path) }
        // No longer an action's, but its bookmark stays for the setting.
        actionPaths.subtract(unused)
    }

    /// Whether the bookmark of `path` is still needed: `exactly` names it, or, when it's a
    /// folder, something in `inside` is in it. `/Users/x/Tools` holds `/Users/x/Tools/a.txt`,
    /// not `/Users/x/ToolsOld/a.txt`.
    nonisolated static func isUsed(_ path: String, exactly: Set<String>, inside: Set<String>) -> Bool {
        if exactly.contains(path) { return true }
        let folder = path.hasSuffix("/") ? path : path + "/"
        return inside.contains { $0.hasPrefix(folder) }
    }

    /// Forgets the bookmarks of apps added with Browse that are no longer in `inUse`.
    static func forgetApps(notIn inUse: Set<String>) {
        guard backend.isActive() else { return }
        for path in unusedApps(among: saved.keys, inUse: inUse) { forget(path) }
    }

    /// The app bundles among `bookmarked` that aren't in `inUse`. Folders and pictures are
    /// forgotten when their setting changes, not here.
    nonisolated static func unusedApps(among bookmarked: some Sequence<String>, inUse: Set<String>) -> [String] {
        bookmarked.filter { ($0 as NSString).pathExtension.lowercased() == "app" && !inUse.contains($0) }.sorted()
    }
}
