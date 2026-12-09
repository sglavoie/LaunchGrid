import Foundation

extension Grid {
    // MARK: Pages

    @discardableResult
    public mutating func addPage(after index: Int? = nil, title: String? = nil) -> Int {
        let at = min(max(0, (index ?? pages.count - 1) + 1), pages.count)
        pages.insert(Page(title: title), at: at)
        return at
    }

    /// Deletes a page; its items move to the end of the previous page (or, for the first
    /// page, to the start of the next one). What doesn't fit there goes on an untitled page in
    /// its place, unless the page after has room for it and no title it would end up under.
    /// A titled next page keeps its own items: those of the first page that don't fit stay
    /// on an untitled page before it.
    public mutating func deletePage(_ index: Int) {
        keepingEmptiedPagesAfterTheirItems { $0.deletePageMovingItsItems(index) }
    }

    mutating func deletePageMovingItsItems(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        let removed = pages.remove(at: index)
        let items = removed.items
        let target = max(0, index - 1)
        let start = index == 0 ? 0 : pages[target].items.count
        // Deleting the first page before a titled one: how many of its items stay on an
        // untitled page in its place, so the titled page's own items aren't pushed off it.
        var head = 0
        if index == 0, let next = pages.first, next.title != nil {
            head = max(0, items.count - max(0, capacity - next.items.count))
        }
        defer {
            // Apps temporarily absent during an update move with the page's visible
            // contents. Otherwise their deleted page ID sends them to the first free
            // slot anywhere in the grid when they return.
            let waiting = Set(recentlyPruned.flatMap { [$0.app.id] + ($0.folderID.map { [$0] } ?? []) })
            for k in recentlyPruned.indices where recentlyPruned[k].pageID == removed.id {
                let slot = min(max(0, Self.slot(after: recentlyPruned[k].before,
                    fallback: recentlyPruned[k].index, in: items.map(\.id))), items.count)
                let page: Int, at: Int
                if head > 0 {
                    // The untitled first page holds `items[..<head]`, the titled one the rest.
                    page = min(slot < head ? slot / capacity : (head + capacity - 1) / capacity, pages.count - 1)
                    at = slot < head ? min(slot - page * capacity, pages[page].items.count)
                                     : min(slot - head, pages[page].items.count)
                } else {
                    let absolute = start + slot
                    page = min(target + absolute / capacity, pages.count - 1)
                    at = min(absolute - (page - target) * capacity, pages[page].items.count)
                }
                recentlyPruned[k].pageID = pages[page].id
                recentlyPruned[k].index = at
                let prefix = pages[page].items.prefix(at).map(\.id)
                let neighbours = (recentlyPruned[k].before ?? []).filter {
                    prefix.contains($0) || waiting.contains($0)
                }
                recentlyPruned[k].before = prefix.filter { !neighbours.contains($0) } + neighbours
                recentlyPruned[k].pageEmptied = false
                recentlyPruned[k].pageIndex = nil
                recentlyPruned[k].pageTitle = nil
                recentlyPruned[k].pageBefore = nil
            }
        }
        if pages.isEmpty {
            pages = [Page(items: items)]
            spill(from: 0)
            return
        }
        if head > 0 {
            pages[0].items.insert(contentsOf: items[head...], at: 0)
            notePrepended(items[head...].map(\.id), toPage: 0)
            pages.insert(Page(items: Array(items[..<head])), at: 0)
            // Only a page holding more than fits (from an older, larger grid) spills here.
            if head > capacity {
                let overflow = Array(pages[0].items[capacity...])
                pages[0].items.removeSubrange(capacity...)
                for (n, chunk) in stride(from: 0, to: overflow.count, by: capacity).enumerated() {
                    pages.insert(Page(items: Array(overflow[chunk..<min(chunk + capacity, overflow.count)])), at: n + 1)
                }
            }
            return
        }
        if index == 0 {
            pages[0].items.insert(contentsOf: items, at: 0)
            notePrepended(items.map(\.id), toPage: 0)
        } else {
            pages[target].items.append(contentsOf: items)
        }
        guard pages[target].items.count > capacity else { return }
        let overflow = Array(pages[target].items[capacity...])
        pages[target].items.removeSubrange(capacity...)
        let next = target + 1
        if pages.indices.contains(next), pages[next].title == nil, pages[next].items.count + overflow.count <= capacity {
            pages[next].items.insert(contentsOf: overflow, at: 0)
            notePrepended(overflow.map(\.id), toPage: next)
        } else {
            pages.insert(Page(items: overflow), at: next)
            spill(from: next)
        }
    }

    /// Runs an edit that can carry the end of a page onto new pages after it: deleting a page,
    /// resizing, ungrouping. A page an update emptied goes back after the pages it remembers;
    /// when the items just before it now sit on later pages, those join what it remembers, so it
    /// still comes back after them rather than ahead of them. When a page now mixes items from
    /// before and after it, no slot keeps it between them, and it is left as it was.
    mutating func keepingEmptiedPagesAfterTheirItems(_ body: (inout Grid) -> Void) {
        func slot(_ entry: PrunedApp) -> Int {
            min(max(0, Self.slot(after: entry.pageBefore, fallback: entry.pageIndex ?? pages.count,
                                 in: pages.map(\.id))), pages.count)
        }
        // A page's items, each folder followed by its members, as they stand once it is ungrouped.
        func flat(_ pages: ArraySlice<Page>) -> [UUID] {
            pages.flatMap { $0.items.flatMap { [$0.id] + ($0.folder?.items.map(\.id) ?? []) } }
        }
        // For each such page, the items before its slot (nearest last) and those after it.
        let waiting = recentlyPruned.indices.filter { recentlyPruned[$0].pageEmptied == true }.map { k in
            let at = slot(recentlyPruned[k])
            return (k, before: flat(pages[..<at]), after: Set(flat(pages[at...])))
        }
        body(&self)
        for (k, itemsBefore, itemsAfter) in waiting
        where recentlyPruned.indices.contains(k) && recentlyPruned[k].pageEmptied == true {
            let at = slot(recentlyPruned[k])
            var last: Int?
            for id in itemsBefore.reversed() {
                if let page = locate(id)?.page { last = page; break }
            }
            guard let last, last >= at, flat(pages[at...last]).allSatisfy({ !itemsAfter.contains($0) }) else { continue }
            let ids = pages.map(\.id)
            var remembered = recentlyPruned[k].pageBefore ?? []
            // Just after the page it went after, so pages pruned after it keep coming back after it.
            let nearest = remembered.lastIndex(where: ids.contains).map { $0 + 1 } ?? 0
            remembered.insert(contentsOf: ids[at...last].filter { !remembered.contains($0) }, at: nearest)
            recentlyPruned[k].pageBefore = remembered
        }
    }

    public mutating func setPageTitle(_ index: Int, _ title: String?) {
        guard pages.indices.contains(index) else { return }
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        pages[index].title = (t?.isEmpty ?? true) ? nil : t
    }
}
