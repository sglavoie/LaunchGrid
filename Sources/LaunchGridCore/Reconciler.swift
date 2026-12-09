import Foundation

public struct ReconcileReport: Equatable, Sendable {
    public var added: [String] = []
    public var removed: [String] = []
    public var moved: [String] = []
    /// Apps that came back soon after being pruned and returned to their old slot.
    public var restored: [String] = []
    public var duplicatesDropped = 0

    public var isEmpty: Bool {
        added.isEmpty && removed.isEmpty && moved.isEmpty && restored.isEmpty && duplicatesDropped == 0
    }
}

/// Merges the installed-app catalog into a grid.
public enum Reconciler {
    /// How long a pruned app keeps its slot, waiting for an updater to put it back.
    public static let restoreWindow: TimeInterval = 3600

    /// Whether an app pruned at `prunedAt` can still come back at `now`. A time up to the
    /// window ahead counts as fresh: after the clock steps back (a correction after sleep),
    /// an app pruned moments ago isn't dropped for good. One further ahead is a damaged record.
    public static func isRecent(_ prunedAt: Date, now: Date) -> Bool {
        (-restoreWindow..<restoreWindow).contains(now.timeIntervalSince(prunedAt))
    }
    /// Bound on `Grid.recentlyPruned`, oldest first out.
    static let pruneMemory = 200
    /// How many preceding neighbours a pruned app remembers to find its way back.
    static let neighbourMemory = 8

    /// - Parameters:
    ///   - autoAdd: append installed apps that are neither on the grid nor in `removedBundleIDs`.
    ///   - pruneMissing: drop apps that are no longer installed. Callers disable this when the
    ///     scan looks unreliable.
    ///   - pruneOnEmpty: an empty scan had a readable root. Unlisted folders and unmounted
    ///     volumes are still protected by `isReachable`.
    ///   - isReachable: whether the scan could have seen the app at this path. Apps on an
    ///     unmounted volume or under a missing scan folder are kept, not pruned.
    ///   - pathExists: whether something is on disk at a path. A ref follows its bundle ID to
    ///     another path, or is pruned, only when its own app is gone from where it was.
    ///   - now: the clock for `Grid.recentlyPruned`; apps pruned within `restoreWindow` of it
    ///     return to their old slot (even with `autoAdd` off) when they show up again.
    ///   - aliases: `AppScanner.ScanResult.aliases`. A ref at an app's real path takes the
    ///     path the scan lists it at, so it isn't added a second time.
    ///   - wasInstalledBefore: whether an app was already at this path before the latest scan.
    ///     A ref whose app is gone follows a copy with another name (its app renamed) only when
    ///     that copy is new: Xcode deleted doesn't make its tile Xcode-beta, there all along.
    public static func reconcile(
        _ grid: inout Grid,
        installed: [InstalledApp],
        autoAdd: Bool,
        pruneMissing: Bool = true,
        pruneOnEmpty: Bool = false,
        isReachable: (String) -> Bool = { _ in true },
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        aliases: [String: String] = [:],
        wasInstalledBefore: (String) -> Bool = { _ in false },
        now: Date = Date()
    ) -> ReconcileReport {
        var report = ReconcileReport()
        let byPath = Dictionary(installed.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let byBundle = Dictionary(grouping: installed.filter { $0.bundleID != nil }, by: { $0.bundleID! })
        let byFoldedPath = Dictionary(installed.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        // A case-only rename either still resolves at the old spelling (on the usual
        // case-insensitive disk), or introduces a new scanned path. A copy that was
        // already installed at another spelling is not the missing app on a
        // case-sensitive disk, even when it has no tile of its own.
        func respelt(at path: String) -> InstalledApp? {
            guard let app = byFoldedPath[path.lowercased()],
                  !wasInstalledBefore(app.path) || pathExists(path) else { return nil }
            return app
        }
        // An excluded copy can be found under another spelling just like a visible tile:
        // a case-only rename or a symlink must not make it a new, unexcluded app. Keep
        // bundle-wide exclusions and paths the scan can't resolve as they were.
        // A copy excluded by path (it shares its bundle ID with another) and then moved, as a
        // tile follows its app: the copy new to this scan with its file name, which no tile owns.
        let tilePaths = Set(grid.allApps.map(\.path))
        var claimedByExclusion = Set(grid.removedBundleIDs)
        func movedCopy(excludedAt key: String) -> String? {
            guard isReachable(key), !pathExists(key) else { return nil }
            let file = (key as NSString).lastPathComponent
            guard let copy = installed.first(where: { app in
                (app.path as NSString).lastPathComponent == file
                    && !wasInstalledBefore(app.path) && !tilePaths.contains(app.path)
                    && !claimedByExclusion.contains(app.path)
                    && app.bundleID.map { (byBundle[$0]?.count ?? 0) > 1 } == true
            }) else { return nil }
            claimedByExclusion.insert(copy.path)
            return copy.path
        }
        grid.removedBundleIDs = Set(grid.removedBundleIDs.sorted().map { key in
            guard key.hasPrefix("/"), byPath[key] == nil else { return key }
            return aliases[key].flatMap { byPath[$0]?.path } ?? respelt(at: key)?.path
                ?? movedCopy(excludedAt: key) ?? key
        })
        var returning = grid.recentlyPruned.filter {
            isRecent($0.prunedAt, now: now)
                && !grid.isExcluded(key: $0.app.key, path: $0.app.path)
        }
        // Exact paths and explicit aliases identify owners without guessing about case.
        // On a case-sensitive volume, a deleted Editor.app must not take editor.app's
        // tile (or its pending restoration) just because their names fold alike.
        let ownedPaths = Set((grid.allApps + returning.map(\.app)).compactMap { ref in
            byPath[ref.path]?.path ?? aliases[ref.path].flatMap { byPath[$0]?.path }
        })
        // Reserve the scan's spelling of every tile's path before following moves. A tile
        // later in visual order can already own a copy through an alias or a case-only
        // rename; an earlier missing tile must not claim that copy and erase its owner.
        // A temporarily pruned tile owns its returning copy too, including its name and
        // folder placement; another missing copy must not consume it before restoration.
        let gridPaths = Set((grid.allApps + returning.map(\.app)).map { ref in
            byPath[ref.path]?.path ?? aliases[ref.path].flatMap { byPath[$0]?.path }
                ?? respelt(at: ref.path)?.path ?? ref.path
        })
        let prune = pruneMissing && (!installed.isEmpty || pruneOnEmpty)
        // Dedup by path: two copies of one app (Xcode and Xcode-beta) share a bundle ID.
        var seen = Set<String>()
        var pruned: [PrunedApp] = []
        // Folders this pass emptied, so older memory entries from them recreate them too.
        var emptiedFolders = Set<UUID>()
        // Pages this pass emptied, which go as Launchpad's do; a returning app brings its back.
        var emptiedPages = Set<UUID>()
        // A copy, so `match` reads no part of `grid` while the loops below write to it.
        let removed = grid.removedBundleIDs
        let exactMoves = exactMoves(of: grid.allApps + returning.map(\.app), byBundle: byBundle,
                                    present: { ref in
            // As `match` has it: only a ref whose app is gone from a reachable path can move, so
            // one still on disk outside the scan, or out of reach, reserves no copy.
            byPath[ref.path] != nil || aliases[ref.path] != nil || !isReachable(ref.path) || pathExists(ref.path)
        }) {
            gridPaths.contains($0.path) || removed.contains($0.key) || removed.contains($0.path)
        }

        /// The installed app `ref` stands for: the one at its path, else (when its own app
        /// is gone from there, not merely out of reach) an unclaimed, unexcluded one with its
        /// bundle ID.
        func match(for ref: AppRef) -> (app: InstalledApp, moved: Bool)? {
            let atPath = byPath[ref.path] ?? aliases[ref.path].flatMap { byPath[$0] }
            // An app whose bundle ID can't be read now (a damaged Info.plist) is still the one there.
            if let atPath, ref.bundleID == nil || atPath.bundleID == nil || atPath.bundleID == ref.bundleID {
                return (atPath, false)
            }
            // The same app with its name now in other capitals (zoom.us.app updated into
            // Zoom.us.app): the case-insensitive disk still finds the old spelling, so the ref
            // would neither follow it nor be pruned, and the new spelling would be added again.
            if atPath == nil, let respelt = respelt(at: ref.path),
               (!ownedPaths.contains(respelt.path) || pathExists(ref.path)),
               !removed.contains(respelt.key), !removed.contains(respelt.path),
               ref.bundleID == nil || respelt.bundleID == nil || respelt.bundleID == ref.bundleID {
                return (respelt, false)
            }
            // With an app still at its path (an update changed the bundle ID, or another app took
            // the spot), a copy that was installed beside it all along is not where it moved.
            if let id = ref.bundleID, atPath != nil || (isReachable(ref.path) && !pathExists(ref.path)),
               let other = likelyMove(of: ref, among: byBundle[id]?.filter {
                   !gridPaths.contains($0.path) && !seen.contains($0.path)
                       && !removed.contains($0.key) && !removed.contains($0.path)
                       && (atPath == nil || !wasInstalledBefore($0.path))
               } ?? [], wasInstalledBefore: wasInstalledBefore,
                  reserved: Set(exactMoves.filter { $0.value != ref.path }.keys)) {
                return (other, true)
            }
            // Another app now lives at this path (e.g. an update changed the bundle ID): adopt
            // it, unless the user excluded that app.
            if let atPath, !removed.contains(atPath.key), !removed.contains(atPath.path) { return (atPath, false) }
            return nil
        }

        /// Returns the refreshed ref, or nil when it should leave the grid. `slot` is only
        /// built for an app actually pruned.
        func refresh(_ ref: AppRef, at slot: () -> PrunedApp) -> AppRef? {
            var ref = ref
            if let (found, moved) = match(for: ref) {
                if moved { report.moved.append(found.name) }
                ref.path = found.path
                ref.name = found.name
                ref.bundleID = found.bundleID ?? ref.bundleID
            } else if prune && isReachable(ref.path) && (byPath[ref.path] != nil || !pathExists(ref.path)) {
                // Pruned once its app is gone from disk, or replaced by one it mustn't become (an
                // excluded app): one the scan missed while it is still there (an update rewriting
                // its Info.plist) keeps its tile.
                report.removed.append(ref.title)
                var slot = slot()
                slot.app = ref
                pruned.append(slot)
                return nil
            }
            guard seen.insert(ref.path).inserted else {
                report.duplicatesDropped += 1
                return nil
            }
            return ref
        }

        // Apps pruned by earlier passes, which no longer show among their old neighbours.
        let earlier = grid.recentlyPruned
        /// The IDs before slot `i` among `ids`, nearest last, counting items an earlier pass
        /// pruned from just before it (`index` gives such an entry's slot there and the ID of
        /// what stood there, if it was in this list). One pruned at slot k sat just before the
        /// item now at k.
        func neighbours(_ ids: [UUID], before i: Int, among records: [PrunedApp]? = nil,
                        index: (PrunedApp) -> (slot: Int, id: UUID, before: [UUID]?)?) -> [UUID] {
            var goneIDs = Set(ids)
            let gone = (records ?? earlier).compactMap { e in
                index(e).flatMap { $0.slot <= i && goneIDs.insert($0.id).inserted ? $0 : nil }
            }
            return Self.interleave(here: Array(ids[..<i]), gone: gone).suffix(neighbourMemory)
        }

        let pageIDs = grid.pages.map(\.id)
        /// The pages before page `p`, nearest last, counting pages an earlier pass emptied from
        /// just before it, as `neighbours` does for items.
        func pagesBefore(_ p: Int) -> [UUID] {
            var gonePages = Set(pageIDs)
            let gone = earlier.compactMap { e -> (slot: Int, id: UUID, before: [UUID]?)? in
                guard e.pageEmptied == true, let at = e.pageIndex, at <= p,
                      gonePages.insert(e.pageID).inserted else { return nil }
                return (at, e.pageID, e.pageBefore)
            }
            return Self.interleave(here: Array(pageIDs[..<p]), gone: gone).suffix(neighbourMemory)
        }
        // Slots this pass removed, as they were before it: on each page, in each folder, and of
        // the pages themselves. Remembered slots are kept in terms of what is left after the pass.
        var removedSlots: [UUID: [Int]] = [:], removedFolderSlots: [UUID: [Int]] = [:]
        var emptiedPageSlots: [Int] = []

        for p in grid.pages.indices {
            let pageID = grid.pages[p].id
            let items = grid.pages[p].items
            defer {
                if !items.isEmpty && grid.pages[p].items.isEmpty {
                    emptiedPages.insert(pageID)
                    emptiedPageSlots.append(p)
                    for k in pruned.indices where pruned[k].pageID == pageID {
                        pruned[k].pageEmptied = true
                        pruned[k].pageIndex = p
                        pruned[k].pageTitle = grid.pages[p].title
                        pruned[k].pageBefore = pagesBefore(p)
                    }
                }
            }
            let itemIDs = items.map(\.id)
            grid.pages[p].items = items.enumerated().compactMap { i, item -> GridItem? in
                func before() -> [UUID] {
                    // A folder an earlier pass emptied comes back with its ID, so it counts as one.
                    neighbours(itemIDs, before: i) { e in
                        guard e.pageID == pageID else { return nil }
                        if let folderID = e.folderID { return e.folderEmptied == true ? (e.index, folderID, e.before) : nil }
                        return (e.index, e.app.id, e.before)
                    }
                }
                let kept: GridItem?
                switch item {
                case .app(let a):
                    kept = refresh(a) { PrunedApp(app: a, prunedAt: now, pageID: pageID, index: i, before: before()) }
                        .map(GridItem.app)
                case .folder(var f):
                    // Positions count every member: actions stay, and an app returning
                    // goes back after the right neighbour, app or action.
                    let (members, folderID, folderName) = (f.items, f.id, f.name)
                    let memberIDs = members.map(\.id)
                    // The user may have moved this folder since an earlier app vanished.
                    // If this pass removes its last app, every waiting app must recreate
                    // it here, regardless of which one returns first. Capture the live
                    // slot before pruning, then settle it with the other removed slots.
                    for k in returning.indices where returning[k].folderID == folderID {
                        returning[k].pageID = pageID
                        returning[k].index = i
                        returning[k].before = before()
                        returning[k].folderName = folderName
                        returning[k].pageEmptied = false
                        returning[k].pageIndex = nil
                        returning[k].pageTitle = nil
                        returning[k].pageBefore = nil
                    }
                    f.items = members.enumerated().compactMap { fi, member in
                        // Not a bundle on disk: an action stays where it is.
                        guard case .app(let a) = member else { return member }
                        let app = refresh(a) {
                            PrunedApp(app: a, prunedAt: now, pageID: pageID, index: i,
                                      folderID: folderID, folderName: folderName, folderIndex: fi,
                                      before: before(),
                                      folderBefore: neighbours(memberIDs, before: fi) { e in e.folderID == folderID ? e.folderIndex.map { ($0, e.app.id, e.folderBefore) } : nil })
                        }
                        if app == nil { removedFolderSlots[folderID, default: []].append(fi) }
                        return app.map(FolderMember.app)
                    }
                    if f.items.isEmpty {
                        for k in pruned.indices where pruned[k].folderID == f.id { pruned[k].folderEmptied = true }
                        emptiedFolders.insert(f.id)
                        kept = nil
                    } else {
                        kept = .folder(f)
                    }
                case .action:
                    // Not a bundle on disk: nothing to prune, refresh or follow.
                    kept = item
                }
                if kept == nil { removedSlots[pageID, default: []].append(i) }
                return kept
            }
        }

        let emptied = grid.pages.enumerated().filter { emptiedPages.contains($0.element.id) }
        grid.pages.removeAll { emptiedPages.contains($0.id) }

        // A slot counted before this pass, as one among what is left: less the slots removed
        // ahead of it. One removed at the slot itself was the item it sat before; it now sits
        // before the next, at the same slot.
        func shifted(_ slot: Int, past removed: [Int]?) -> Int {
            slot - (removed?.count(where: { $0 < slot }) ?? 0)
        }
        func settled(_ entry: PrunedApp) -> PrunedApp {
            var entry = entry
            entry.index = shifted(entry.index, past: removedSlots[entry.pageID])
            if let id = entry.folderID, let fi = entry.folderIndex { entry.folderIndex = shifted(fi, past: removedFolderSlots[id]) }
            if entry.pageEmptied == true, let at = entry.pageIndex { entry.pageIndex = shifted(at, past: emptiedPageSlots) }
            return entry
        }
        pruned = pruned.map(settled)

        // Bring back recently pruned apps that reappeared, then remember the newly pruned.
        var memory: [PrunedApp] = []
        for var entry in returning {
            // Its folder (or page) outlived it until this pass pruned the folder's last app.
            if let id = entry.folderID, emptiedFolders.contains(id) { entry.folderEmptied = true }
            if let (p, page) = emptied.first(where: { $0.element.id == entry.pageID }) {
                (entry.pageEmptied, entry.pageIndex, entry.pageTitle) = (true, p, page.title)
                entry.pageBefore = pagesBefore(p)
            }
            entry = settled(entry)
            guard let (found, _) = match(for: entry.app) else {
                memory.append(entry)
                continue
            }
            if seen.contains(found.path) || grid.isExcluded(found) { continue }
            entry.app.path = found.path
            entry.app.name = found.name
            entry.app.bundleID = found.bundleID ?? entry.app.bundleID
            seen.insert(found.path)
            grid.restore(entry)
            report.restored.append(entry.app.title)
        }
        grid.recentlyPruned = Array((memory + pruned).suffix(pruneMemory))

        if autoAdd {
            let fresh = installed
                .filter { !seen.contains($0.path) && !grid.isExcluded($0) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            var paths = seen
            let unique = fresh.filter { paths.insert($0.path).inserted }
            grid.appendAtEnd(unique.map { .app($0.makeRef()) })
            report.added = unique.map(\.name)
        }

        grid.normalize()
        // A partial return can recreate a folder or page while other apps still wait.
        // Once it exists again, a later disappearance may be the user's edit, so the
        // remaining records must not recreate it. A new prune can set these flags again.
        let livePages = Set(grid.pages.map(\.id))
        let liveFolders = Set(grid.pages.flatMap { $0.items.compactMap(\.folder).map(\.id) })
        for i in grid.recentlyPruned.indices {
            if livePages.contains(grid.recentlyPruned[i].pageID) {
                // Where the page came back is no longer needed, as when its folder is found live.
                grid.recentlyPruned[i].pageEmptied = false
                grid.recentlyPruned[i].pageIndex = nil
                grid.recentlyPruned[i].pageTitle = nil
                grid.recentlyPruned[i].pageBefore = nil
            }
            if let id = grid.recentlyPruned[i].folderID, liveFolders.contains(id) {
                grid.recentlyPruned[i].folderEmptied = false
            }
        }
        // Apps still waiting in a folder that is live again (a return recreated it, or the user
        // moved it) take its slot now, as the next pass would: then a scan again changes nothing.
        // Each record's neighbours count the others, so until they settle.
        for _ in 0..<4 {
            let records = grid.recentlyPruned
            var changed = false
            for page in grid.pages {
                let ids = page.items.map(\.id)
                for (i, item) in page.items.enumerated() {
                    guard let folder = item.folder else { continue }
                    let fresh = neighbours(ids, before: i, among: records) { e in
                        guard e.pageID == page.id else { return nil }
                        if let folderID = e.folderID { return e.folderEmptied == true ? (e.index, folderID, e.before) : nil }
                        return (e.index, e.app.id, e.before)
                    }
                    for k in grid.recentlyPruned.indices where grid.recentlyPruned[k].folderID == folder.id {
                        let entry = grid.recentlyPruned[k]
                        if entry.pageID == page.id, entry.index == i, entry.folderName == folder.name,
                           entry.pageEmptied != true, entry.pageBefore == nil, entry.before == fresh { continue }
                        grid.recentlyPruned[k].pageID = page.id
                        grid.recentlyPruned[k].index = i
                        grid.recentlyPruned[k].before = fresh
                        grid.recentlyPruned[k].folderName = folder.name
                        grid.recentlyPruned[k].pageEmptied = false
                        grid.recentlyPruned[k].pageIndex = nil
                        grid.recentlyPruned[k].pageTitle = nil
                        grid.recentlyPruned[k].pageBefore = nil
                        changed = true
                    }
                }
            }
            if !changed { break }
        }
        return report
    }

    /// `here` with `gone` among them: one gone at slot k sat just before the item now at k.
    /// Several gone at one slot go in the order their own remembered neighbours give, one
    /// listing another standing after it; otherwise oldest first, as they stood.
    static func interleave(here: [UUID], gone: [(slot: Int, id: UUID, before: [UUID]?)]) -> [UUID] {
        var out: [UUID] = []
        for k in 0...here.count {
            var run = gone.filter { $0.slot == k }
            while !run.isEmpty {
                let left = Set(run.map(\.id))
                let next = run.firstIndex { !($0.before ?? []).contains(where: left.contains) } ?? 0
                out.append(run.remove(at: next).id)
            }
            if k < here.count { out.append(here[k]) }
        }
        return out
    }

    /// Of the copies of a moved app (same bundle ID), the one it most likely moved to: the
    /// one with its file name, then the one with its name, then the first that is new (the
    /// app renamed), not one that was there beside it all along. That last guess skips the
    /// copies in `reserved`, which another tile's file name or name points to.
    static func likelyMove(of ref: AppRef, among candidates: [InstalledApp],
                           wasInstalledBefore: (String) -> Bool = { _ in false },
                           reserved: Set<String> = []) -> InstalledApp? {
        exactMove(of: ref, among: candidates)
            ?? candidates.first { !wasInstalledBefore($0.path) && !reserved.contains($0.path) }
    }

    /// The copy with `ref`'s file name, else the one with its name.
    static func exactMove(of ref: AppRef, among candidates: [InstalledApp]) -> InstalledApp? {
        let file = (ref.path as NSString).lastPathComponent
        return candidates.first { ($0.path as NSString).lastPathComponent == file }
            ?? candidates.first { $0.name == ref.name }
    }

    /// For each tile whose app is gone from its path, the copy its file name or name points to.
    /// Tiles are followed in visual order, so without these a deleted Xcode-beta earlier on the
    /// grid would take the moved Xcode.app as "the first new copy" and leave Xcode's own tile
    /// to be pruned. Keyed by the copy's path, to the ref path of the tile it belongs to.
    static func exactMoves(of refs: [AppRef], byBundle: [String: [InstalledApp]], present: (AppRef) -> Bool,
                           excluded: (InstalledApp) -> Bool) -> [String: String] {
        var out: [String: String] = [:]
        for ref in refs where !present(ref) {
            guard let id = ref.bundleID,
                  let copy = exactMove(of: ref, among: (byBundle[id] ?? []).filter { !excluded($0) }),
                  out[copy.path] == nil else { continue }
            out[copy.path] = ref.path
        }
        return out
    }
}
