import Foundation

extension Grid {
    // MARK: Folders

    /// Groups items (apps, actions, folders) into a new folder placed where `anchor` (or the
    /// first item) was. Folders among the items are flattened, since folders cannot nest.
    /// Search-only actions have no slot and stay where they are.
    @discardableResult
    public mutating func group(_ ids: [UUID], name: String, anchor: UUID? = nil) -> UUID? {
        let ids = onPages(ids)
        let anchor = anchor.flatMap { locate($0) == nil ? nil : $0 }
        guard let anchorID = anchor ?? ids.first, let loc = locate(anchorID) else { return nil }
        let target = loc.folderIndex == nil ? loc : ItemLocation(page: loc.page, index: loc.index)
        // Count items before the anchor on its page that will be detached, to keep its slot.
        let wanted = Set(ids)
        let shift = pages[target.page].items[..<target.index].filter { wanted.contains($0.id) }.count
        // The folder takes the anchor's place; the other items left theirs.
        let anchorStays = loc.folderIndex == nil && wanted.contains(anchorID)
        forgetNeighbours(ids.filter { !anchorStays || $0 != anchorID })
        let taken = detach(ids)
        let members = taken.flatMap(\.members)
        guard !members.isEmpty else { return nil }
        let folder = Folder(name: name, items: members)
        let index = min(target.index - shift, pages[target.page].items.count)
        pages[target.page].items.insert(.folder(folder), at: max(0, index))
        normalize()
        if anchorStays { replaceNeighbour(anchorID, with: [folder.id]) }
        movePrunedContents(of: taken, to: folder.id, at: 0)
        return folder.id
    }

    /// Adds items (apps, actions, folders) to an existing folder at member position `index`;
    /// folders among them are flattened into it. Search-only actions stay where they are.
    public mutating func addToFolder(_ ids: [UUID], folder folderID: UUID, at index: Int? = nil) {
        let moving = onPages(ids).filter { $0 != folderID }
        forgetNeighbours(moving)
        let taken = detach(moving)
        let members = taken.flatMap(\.members)
        guard let loc = locate(folderID), loc.folderIndex == nil,
              case .folder(var f) = pages[loc.page].items[loc.index] else {
            // Folder vanished (or the ID isn't a folder); put the items back somewhere visible.
            appendToFirstFree(members.map(\.gridItem))
            normalize()
            return
        }
        let i = min(max(0, index ?? f.items.count), f.items.count)
        f.items.insert(contentsOf: members, at: i)
        pages[loc.page].items[loc.index] = .folder(f)
        normalize()
        movePrunedContents(of: taken, to: folderID, at: i)
    }

    /// Spring cleaning: puts apps and actions away in the attic, a folder at the end of the
    /// grid, made there (named `name`) when `attic` names no folder. Folders among `ids`, what's
    /// already in the attic and search-only actions stay where they are; pages the move empties
    /// go. Returns the attic's ID, or nil when nothing moved.
    @discardableResult
    public mutating func moveToAttic(_ ids: [UUID], attic: UUID? = nil, name: String) -> UUID? {
        let attic = (attic ?? atticFolderID).flatMap { folder($0) == nil ? nil : $0 }
        let moving = onPages(ids).filter { id in
            guard let item = item(id), item.folder == nil else { return false }
            return attic == nil || folder(containing: id)?.id != attic
        }
        guard !moving.isEmpty else { return nil }
        if let attic {
            removingEmptiedPages { $0.addToFolder(moving, folder: attic) }
            atticFolderID = attic
            return attic
        }
        let folder = Folder(name: name, items: [])
        removingEmptiedPages { g in
            g.forgetNeighbours(moving)
            let members = g.detach(moving).flatMap(\.members)
            g.normalize()
            var filled = folder
            filled.items = members
            g.appendAtEnd([.folder(filled)])
        }
        atticFolderID = folder.id
        return folder.id
    }

    /// The IDs of items on a page (folder members too): search-only actions have no slot.
    func onPages(_ ids: [UUID]) -> [UUID] {
        ids.filter { locate($0) != nil }
    }

    /// Flattening a folder also moves the apps an updater temporarily took out of it.
    /// Their remembered neighbours follow them, preserving their order when they return;
    /// removing the destination folder meanwhile must exclude them with its visible apps.
    mutating func movePrunedContents(of items: [GridItem], to folderID: UUID, at index: Int) {
        guard !recentlyPruned.isEmpty, let loc = locate(folderID),
              let destination = folder(folderID) else { return }
        var offset = index
        for item in items {
            defer { offset += item.members.count }
            guard let source = item.folder else { continue }
            let prefix = destination.itemIDs.prefix(offset)
            for k in recentlyPruned.indices where recentlyPruned[k].folderID == source.id {
                var entry = recentlyPruned[k]
                let slot = min(max(0, entry.folderIndex ?? source.items.count), source.items.count)
                entry.folderBefore = prefix + (entry.folderBefore ?? Array(source.itemIDs.prefix(slot)))
                entry.folderIndex = offset + slot
                entry.folderID = folderID
                entry.folderName = destination.name
                entry.folderEmptied = false
                entry.pageID = pages[loc.page].id
                entry.index = loc.index
                entry.before = pages[loc.page].items.prefix(loc.index).map(\.id)
                entry.pageEmptied = false
                entry.pageIndex = nil
                entry.pageTitle = nil
                entry.pageBefore = nil
                recentlyPruned[k] = entry
            }
        }
    }

    /// Replaces a folder by its apps and actions, in place.
    public mutating func ungroup(_ folderID: UUID) {
        keepingEmptiedPagesAfterTheirItems { $0.ungroupInPlace(folderID) }
    }

    mutating func ungroupInPlace(_ folderID: UUID) {
        guard let loc = locate(folderID), loc.folderIndex == nil,
              case .folder(let f) = pages[loc.page].items[loc.index] else { return }
        pages[loc.page].items.replaceSubrange(loc.index...loc.index, with: f.items.map(\.gridItem))
        spill(from: loc.page)
        // An updater may have taken some apps out before the folder was moved or
        // ungrouped. Their fallback slots now belong among its expanded contents;
        // their folder neighbours still tell them apart when those contents spill.
        for k in recentlyPruned.indices where recentlyPruned[k].folderID == folderID {
            var entry = recentlyPruned[k]
            let slot = min(max(0, Self.slot(after: entry.folderBefore,
                fallback: entry.folderIndex ?? f.items.count, in: f.itemIDs)), f.items.count)
            let absolute = loc.index + slot
            let page = min(loc.page + absolute / capacity, pages.count - 1)
            let index = min(absolute - (page - loc.page) * capacity, pages[page].items.count)
            entry.pageID = pages[page].id
            entry.index = index
            entry.before = pages[page].items.prefix(index).map(\.id)
            entry.folderBefore = entry.folderBefore ?? Array(f.itemIDs.prefix(slot))
            entry.folderEmptied = false
            entry.pageEmptied = false
            entry.pageIndex = nil
            entry.pageTitle = nil
            entry.pageBefore = nil
            recentlyPruned[k] = entry
        }
        // Apps waiting after the folder now go after its last item.
        replaceNeighbour(folderID, with: f.itemIDs)
    }

    // MARK: Waiting apps' neighbours

    /// Items the user is moving away from their slots: apps an updater took out go back after
    /// their nearest remembered neighbour wherever it is, so they would follow these. They
    /// stop counting, and an app's fallback slot on their page closes up behind them.
    /// Call before the items move, while their places are still known.
    mutating func forgetNeighbours(_ ids: [UUID]) {
        guard !recentlyPruned.isEmpty, !ids.isEmpty else { return }
        let gone = Set(ids)
        for k in recentlyPruned.indices {
            guard let before = recentlyPruned[k].before, before.contains(where: gone.contains) else { continue }
            let pageID = recentlyPruned[k].pageID
            let fromItsPage = before.filter { id in
                gone.contains(id) && locate(id).map { $0.folderIndex == nil && pages[$0.page].id == pageID } == true
            }.count
            recentlyPruned[k].before = before.filter { !gone.contains($0) }
            recentlyPruned[k].index = max(0, recentlyPruned[k].index - fromItsPage)
        }
    }

    /// An item replaced in place by others (a folder by its contents, an item by the folder
    /// made on it): apps waiting after it go after the last of those instead.
    mutating func replaceNeighbour(_ id: UUID, with ids: [UUID]) {
        for k in recentlyPruned.indices {
            guard let before = recentlyPruned[k].before, before.contains(id) else { continue }
            // Nearest last: keep each ID's last occurrence.
            var seen = Set<UUID>()
            let replaced = before.flatMap { $0 == id ? ids : [$0] }
            recentlyPruned[k].before = Array(replaced.reversed().filter { seen.insert($0).inserted }.reversed())
        }
    }
}
