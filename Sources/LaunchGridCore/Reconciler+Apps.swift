import Foundation

extension Reconciler {
    /// Installed apps that are not on the grid, for "Add Missing Apps…". A copy sharing its
    /// bundle ID with one on the grid (Xcode-beta beside Xcode) counts as missing. As in
    /// `reconcile`, a ref out of reach (its volume ejected) isn't taken to have moved, so it
    /// doesn't hide an installed copy until it comes back. A ref still present outside the
    /// scan folders doesn't claim another copy either; `pathExists` can use cached disk reads.
    public static func missingApps(in grid: Grid, installed: [InstalledApp],
                                   isReachable: (String) -> Bool = { _ in true },
                                   pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
                                   wasInstalledBefore: (String) -> Bool = { _ in false }) -> [InstalledApp] {
        let paths = Set(grid.allApps.map(\.path))
        let installedPaths = Set(installed.map(\.path))
        // A ref pointing nowhere installed is its app, moved: it stands for one copy with its
        // key (the likeliest), which isn't missing. Other copies still are.
        let offGrid = installed.filter { !paths.contains($0.path) }
        let byKey = Dictionary(grouping: offGrid, by: \.key)
        var claimed = Set<String>()
        let reservations = exactMoves(of: grid.allApps, byBundle: byKey, present: {
            installedPaths.contains($0.path) || !isReachable($0.path) || pathExists($0.path)
        }) {
            grid.isExcluded($0)
        }
        for ref in grid.allApps where !installedPaths.contains(ref.path) && isReachable(ref.path) && !pathExists(ref.path) {
            // As in reconcile, a stale tile cannot follow an excluded copy. That copy
            // stays in the picker so the user can explicitly include it again.
            let free = (byKey[ref.key] ?? []).filter { !claimed.contains($0.path) && !grid.isExcluded($0) }
            let reserved = Set(reservations.filter { $0.value != ref.path }.keys)
            if let copy = likelyMove(of: ref, among: free, wasInstalledBefore: wasInstalledBefore, reserved: reserved) {
                claimed.insert(copy.path)
            }
        }
        return offGrid
            .filter { !claimed.contains($0.path) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Adds apps explicitly, clearing them from the removed list. `installed` tells which
    /// apps share a bundle ID, so including one copy keeps the others excluded. An app picked
    /// at its real path (`aliases`, from the scan) is added at the path the scan lists it at.
    public static func add(_ apps: [InstalledApp], to grid: inout Grid, installed: [InstalledApp] = [],
                           aliases: [String: String] = [:]) {
        let byPath = Dictionary(installed.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let byFoldedPath = Dictionary(installed.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        func scanned(at path: String) -> InstalledApp? {
            byPath[path] ?? aliases[path].flatMap { byPath[$0] } ?? byFoldedPath[path.lowercased()]
        }
        // Use the scan's spelling before clearing exclusions too: a differently capitalized
        // path must clear the same copy's exclusion, or rebuilding would remove it again.
        let apps = apps.map { scanned(at: $0.path) ?? $0 }
        grid.removedBundleIDs = Set(grid.removedBundleIDs.map { key in
            key.hasPrefix("/") ? scanned(at: key)?.path ?? key : key
        })
        // Compare existing tiles through the same aliases as the picked apps. Exact scanned
        // paths stay distinct: a case-sensitive volume can contain both Editor and editor.
        // Without a scanned match, keep recognizing alternative capitalization as before.
        func identity(_ path: String) -> String { scanned(at: path)?.path ?? path.lowercased() }
        var paths = Set(grid.allApps.map { identity($0.path) })
        // `insert` also drops an app listed twice in `apps`.
        let new = apps.filter { paths.insert(identity($0.path)).inserted }
        let copies = CopyIndex(installed + apps)
        for app in apps { grid.setExcluded(app, false, copies: copies) }
        grid.appendAtEnd(new.map { .app($0.makeRef()) })
    }

    /// Applies a choice of which apps belong on the grid. Excluded apps leave it (folders and
    /// pages they empty go too) and are remembered as removed; included ones are added back.
    /// - Parameter isStale: whether a path holds an app no longer there (gone from a reachable
    ///   place, not merely on an unmounted volume). A tile left at such a path is the excluded
    ///   app's old place, not another copy of it, so it leaves with it.
    public static func choose(include: [InstalledApp], exclude: [InstalledApp], in grid: inout Grid,
                              installed: [InstalledApp] = [], isStale: (String) -> Bool = { _ in false }) {
        let among = installed.filter { !isStale($0.path) } + include + exclude
            + grid.allApps.filter { !isStale($0.path) }.map(InstalledApp.init)
            // A temporarily missing copy still has its own inclusion choice.
            + grid.recentlyPruned.map { InstalledApp($0.app) }
        let copies = CopyIndex(among)
        let paths = Set(exclude.map(\.path))
        // Match by key too (a ref whose path is stale), unless other copies share that key.
        let keys = Set(exclude.filter { !copies.hasCopies($0) }.map(\.key))
        let ids = grid.allApps.filter { paths.contains($0.path) || keys.contains($0.key) }.map(\.id)
        // Only taken off: the exclusions recorded below cover every tile matched, and `remove`
        // would count a stale tile as another copy again.
        grid.removingEmptiedPages { $0.detach(ids); $0.normalize() }
        for app in exclude { grid.setExcluded(app, true, copies: copies) }
        add(include, to: &grid, installed: among)
    }
}
