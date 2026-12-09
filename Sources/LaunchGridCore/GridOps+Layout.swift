import Foundation

extension Grid {
    // MARK: Resizing

    /// The most rows or columns a grid file may have and still load.
    public static let maxDimension = 50

    /// Changes the grid size. When every page still fits, the pages stay as they are, so a
    /// layout built by category keeps its pages. Otherwise every item re-flows, in order, so
    /// each page is filled before the next one starts; an empty page stays where it was, between
    /// the items around it. Page `n` keeps the old page `n`'s ID, and takes the title of the page
    /// its first item came from, so a title stays with what it names.
    public mutating func resize(rows: Int, columns: Int) {
        keepingEmptiedPagesAfterTheirItems { $0.resizeReflowing(rows: rows, columns: columns) }
    }

    mutating func resizeReflowing(rows: Int, columns: Int) {
        // A size a saved file can't be loaded back with would set the whole layout aside.
        let rows = min(max(1, rows), Grid.maxDimension), columns = min(max(1, columns), Grid.maxDimension)
        guard pages.contains(where: { $0.items.count > rows * columns }) else {
            self.rows = rows
            self.columns = columns
            return
        }
        // Before the new size spills items onto later pages.
        let titles = Dictionary(pages.flatMap { page in page.items.map { ($0.id, page.title) } },
                                uniquingKeysWith: { a, _ in a })
        self.rows = rows
        self.columns = columns
        // Drops empty folders; spilling now would fill the empty pages kept below.
        for p in pages.indices {
            pages[p].items.removeAll { if case .folder(let f) = $0 { return f.items.isEmpty } else { return false } }
        }
        // Where each page started, to follow its ID when re-flowing packs it into another page.
        let firstItems = Dictionary(pages.compactMap { p in p.items.first.map { (p.id, $0.id) } },
                                    uniquingKeysWith: { a, _ in a })
        // Each run of pages between empty ones re-flows on its own, keeping its pages' IDs.
        var result: [Page] = []
        var run: [Page] = []
        func flush() {
            guard !run.isEmpty else { return }
            var part = self
            part.pages = run
            part.flow(run.flatMap(\.items))
            for p in part.pages.indices { part.pages[p].title = part.pages[p].items.first.flatMap { titles[$0.id] ?? nil } }
            result += part.pages
            run = []
        }
        for page in pages {
            if page.items.isEmpty {
                flush()
                result.append(page)
            } else {
                run.append(page)
            }
        }
        flush()
        pages = result
        // Apps temporarily absent during an update go back where their page's items went: not
        // to the first free slot in the grid when that page re-flowed into another one, nor
        // ahead of the items re-flowing put before them on their own page.
        for k in recentlyPruned.indices {
            guard let first = firstItems[recentlyPruned[k].pageID],
                  let p = pages.firstIndex(where: { $0.items.contains { $0.id == first } }),
                  let at = pages[p].items.firstIndex(where: { $0.id == first }),
                  pages[p].id != recentlyPruned[k].pageID || at > 0 else { continue }
            recentlyPruned[k].pageID = pages[p].id
            recentlyPruned[k].index = min(at + recentlyPruned[k].index, pages[p].items.count)
            recentlyPruned[k].before = pages[p].items.prefix(at).map(\.id) + (recentlyPruned[k].before ?? [])
        }
    }

    /// The grid as a resize would leave it, so the UI can warn before re-flowing.
    public func resized(rows: Int, columns: Int) -> Grid {
        var copy = self
        copy.resize(rows: rows, columns: columns)
        return copy
    }

    /// Number of pages a resize would produce.
    public func pageCountAfterResize(rows: Int, columns: Int) -> Int {
        resized(rows: rows, columns: columns).pages.count
    }

    /// Whether `other` (the grid resized, say) has any item on another page, or any page
    /// titled differently.
    public func pagesDiffer(from other: Grid) -> Bool {
        let layout = { (g: Grid) in g.pages.map { $0.items.map(\.id) } }
        return layout(other) != layout(self) || other.pages.map(\.title) != pages.map(\.title)
    }

    // MARK: Sorting

    /// Actions sort by title among the apps; `folders` places only folders.
    static func sorted(_ items: [GridItem], folders: FolderPlacement) -> [GridItem] {
        let byTitle: (GridItem, GridItem) -> Bool = {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        switch folders {
        case .mixed:
            return items.sorted(by: byTitle)
        case .first, .last:
            let f = items.filter { $0.folder != nil }.sorted(by: byTitle)
            let a = items.filter { $0.folder == nil }.sorted(by: byTitle)
            return folders == .first ? f + a : a + f
        }
    }

    public mutating func sortPage(_ index: Int, folders: FolderPlacement = .first) {
        guard pages.indices.contains(index) else { return }
        pages[index].items = Grid.sorted(pages[index].items, folders: folders)
    }

    /// Sorts every top-level item and re-flows them across pages. Folders stay intact; page
    /// `n` keeps the old page `n`'s ID. Titles go: the pages no longer hold what they named.
    public mutating func sortEverything(folders: FolderPlacement = .first) {
        flow(Grid.sorted(pages.flatMap(\.items), folders: folders))
        for p in pages.indices { pages[p].title = nil }
    }

    /// Where a hue (0..<1) falls in the spectrum a colour sort runs through: from red, with the
    /// reds just below 1 brought round to the start beside those just above 0.
    static func spectrumPosition(_ hue: Double) -> Double {
        let h = hue - hue.rounded(.down)
        return (h + 0.04).truncatingRemainder(dividingBy: 1)
    }

    /// `items` in the order of the spectrum: red, orange, yellow, green, blue, purple, then the
    /// grey ones (`hue` gives nil for them) by name. Equal hues keep name order. `folders`
    /// places folders as a sort by name does; mixed in, a folder goes by its own hue.
    static func colourSorted(_ items: [GridItem], folders: FolderPlacement, hue: (GridItem) -> Double?) -> [GridItem] {
        let byTitle: (GridItem, GridItem) -> Bool = {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        func spectrum(_ list: [GridItem]) -> [GridItem] {
            let keyed = list.map { ($0, hue($0).map(spectrumPosition)) }
            let coloured = keyed.compactMap { item, key in key.map { (item, $0) } }
                .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : byTitle($0.0, $1.0) }
                .map(\.0)
            let grey = keyed.filter { $0.1 == nil }.map(\.0).sorted(by: byTitle)
            return coloured + grey
        }
        switch folders {
        case .mixed:
            return spectrum(items)
        case .first, .last:
            let f = spectrum(items.filter { $0.folder != nil })
            let a = spectrum(items.filter { $0.folder == nil })
            return folders == .first ? f + a : a + f
        }
    }

    /// Sorts every top-level item by colour and re-flows them across pages, like
    /// `sortEverything`: folders stay intact and page titles go.
    public mutating func sortEverythingByColour(folders: FolderPlacement = .first, hue: (GridItem) -> Double?) {
        flow(Grid.colourSorted(pages.flatMap(\.items), folders: folders, hue: hue))
        for p in pages.indices { pages[p].title = nil }
    }

    /// Lays `items` out over full pages; page `n` keeps the old page `n`'s ID and title.
    mutating func flow(_ items: [GridItem]) {
        let old = pages
        pages = stride(from: 0, to: max(items.count, 1), by: capacity).enumerated().map { n, start in
            let chunk = items.isEmpty ? [] : Array(items[start..<min(start + capacity, items.count)])
            return n < old.count ? Page(id: old[n].id, title: old[n].title, items: chunk) : Page(items: chunk)
        }
    }
}
