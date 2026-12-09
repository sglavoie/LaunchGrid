import Foundation

extension InstalledApp {
    init(_ ref: AppRef) {
        self.init(bundleID: ref.bundleID, path: ref.path, name: ref.name)
    }
}

/// Paths per bundle ID, built once so looking up an app's copies doesn't rescan the list.
struct CopyIndex {
    private var paths: [String: Set<String>] = [:]

    init(_ apps: [InstalledApp]) {
        for app in apps {
            if let id = app.bundleID { paths[id, default: []].insert(app.path) }
        }
    }

    /// Paths of the other apps sharing `app`'s bundle ID (Xcode and Xcode-beta).
    func copies(of app: InstalledApp) -> Set<String> {
        guard let id = app.bundleID, var found = paths[id] else { return [] }
        found.remove(app.path)
        return found
    }

    func hasCopies(_ app: InstalledApp) -> Bool { !copies(of: app).isEmpty }
}

extension Grid {
    /// Excluded by bundle ID (every copy) or by path (that copy only).
    public func isExcluded(key: String, path: String) -> Bool {
        removedBundleIDs.contains(key) || removedBundleIDs.contains(path)
    }

    public func isExcluded(_ app: InstalledApp) -> Bool {
        isExcluded(key: app.key, path: app.path)
    }

    /// Records or clears one app's exclusion. A copy sharing its bundle ID with another in
    /// `among` is excluded by path, and including it when the whole bundle ID was excluded
    /// keeps the other copies out.
    public mutating func setExcluded(_ app: InstalledApp, _ excluded: Bool, among: [InstalledApp]) {
        setExcluded(app, excluded, copies: CopyIndex(among))
    }

    /// Clears `include`'s exclusions and records `exclude`'s, indexing `among` once.
    public mutating func setExcluded(include: [InstalledApp], exclude: [InstalledApp], among: [InstalledApp]) {
        let copies = CopyIndex(among)
        for app in include { setExcluded(app, false, copies: copies) }
        for app in exclude { setExcluded(app, true, copies: copies) }
    }

    /// `setExcluded(_:_:among:)` with the copies indexed once, for callers setting many apps.
    mutating func setExcluded(_ app: InstalledApp, _ excluded: Bool, copies index: CopyIndex) {
        let copies = index.copies(of: app)
        if excluded {
            removedBundleIDs.insert(copies.isEmpty ? app.key : app.path)
        } else {
            removedBundleIDs.remove(app.path)
            if removedBundleIDs.remove(app.key) != nil { removedBundleIDs.formUnion(copies) }
        }
    }
}

extension Grid {
    /// Puts a pruned app back where it was, recreating its folder and page if pruning emptied them.
    mutating func restore(_ entry: PrunedApp) {
        if let folderID = entry.folderID {
            if let loc = locate(folderID), loc.folderIndex == nil, case .folder(var f) = pages[loc.page].items[loc.index] {
                let at = Self.slot(after: entry.folderBefore, fallback: entry.folderIndex ?? f.items.count, in: f.itemIDs)
                f.items.insert(.app(entry.app), at: min(max(0, at), f.items.count))
                pages[loc.page].items[loc.index] = .folder(f)
                return
            }
            if entry.folderEmptied == true {
                place(.folder(Folder(id: folderID, name: entry.folderName ?? String(localized: "Folder"), apps: [entry.app])), entry)
            } else {
                // Ungrouped contents can span pages, especially after earlier apps
                // return and spill them onward. Follow the nearest former folder
                // neighbour that is still a top-level item, rather than the old
                // folder's slot (which would put every returning app before it).
                for id in (entry.folderBefore ?? []).reversed() {
                    if let loc = locate(id), loc.folderIndex == nil {
                        insert([.app(entry.app)], page: loc.page, at: loc.index + 1)
                        return
                    }
                }
                place(.app(entry.app), entry) // the user ungrouped or emptied it meanwhile
            }
        } else {
            place(.app(entry.app), entry)
        }
    }

    private mutating func place(_ item: GridItem, _ entry: PrunedApp) {
        // Resizing, sorting or dragging can carry its old neighbours to another page while
        // it was away; it follows the nearest one still at the top level, wherever it is.
        for id in (entry.before ?? []).reversed() {
            if let loc = locate(id), loc.folderIndex == nil {
                insert([item], page: loc.page, at: loc.index + 1)
                return
            }
        }
        if let p = pages.firstIndex(where: { $0.id == entry.pageID }) {
            insert([item], page: p, at: Self.slot(after: entry.before, fallback: entry.index, in: pages[p].items.map(\.id)))
        } else if entry.pageEmptied == true {
            let page = Page(id: entry.pageID, title: entry.pageTitle, items: [item])
            // Its page was the only one, so `normalize` left a blank page in its place.
            if pages.count == 1, pages[0].items.isEmpty, pages[0].title == nil {
                pages = [page]
                return
            }
            let at = Self.slot(after: entry.pageBefore, fallback: entry.pageIndex ?? pages.count, in: pages.map(\.id))
            pages.insert(page, at: min(max(0, at), pages.count))
        } else {
            appendToFirstFree([item])
        }
    }

    /// Just after the nearest remembered neighbour still present. With none left, the start
    /// if every item before it was remembered, else the old index. `before` can also list
    /// apps pruned before it, so it can hold more than the items that stood before it.
    static func slot(after before: [UUID]?, fallback: Int, in ids: [UUID]) -> Int {
        guard let before else { return fallback }
        for id in before.reversed() {
            if let i = ids.firstIndex(of: id) { return i + 1 }
        }
        return before.count >= fallback ? 0 : fallback
    }
}
