import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Mutations

    /// Applies a user-visible change as one undo step.
    func apply(_ change: (inout Grid) -> Void) {
        var g = grid
        change(&g)
        guard g != grid else { return }
        undoStack.append(grid)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        let old = grid
        grid = g
        afterChange(from: old)
    }

    /// Replaces the whole grid (import, rebuild, load) as one undo step. `keepingActions`
    /// carries the current actions over to `new` (a rebuild or an import of apps only, which
    /// would otherwise drop them); a grid file brings its own.
    func replaceGrid(_ new: Grid, keepingActions: Bool = false) {
        var new = new
        new.hasCreatedLayout = true
        if let legacy = prefs.legacyAtticID(for: new) { new.atticFolderID = legacy }
        // A loaded file can reuse the same IDs. Close against the old layout so its
        // folder selection cannot survive out of sight in the replacement.
        if openFolderID != nil { closeFolder() }
        // Actions made before the first layout (New Action… in the menu bar or Settings) go on
        // it, or building it would drop them.
        if keepingActions || !hasGridFile {
            for action in grid.allActions where new.item(action.id) == nil { new.addAction(action) }
        }
        if !hasGridFile {
            introPending = !Motion.reduced
            tourPending = Self.toursByItself && !prefs.firstsSeen.contains(Self.tourSeen)
            prefs.firstsSeen.insert(Self.firstsChecked)
            // Nothing worth undoing back to (first run), whatever was changed before it (the grid
            // size). Redo history would replay edits of the empty grid over the new one.
            undoStack.removeAll()
            redoStack.removeAll()
            let old = grid
            grid = new
            afterChange(from: old)
        } else {
            apply { $0 = new }
        }
        hasGridFile = true
        currentPage = 0
        openFolderID = nil
        folderPage = 0
        // Replacing a layout leaves the old page or folder. Its focused index may not
        // exist on the first page; search results keep their independently adjusted focus.
        if query.isEmpty { focusIndex = nil }
        reconcile()
        IconProvider.shared.prewarm(grid.allApps.map(\.path))
    }

    /// A loaded or imported layout with the user's current exclusions added to its own, minus
    /// the apps it has on it: apps excluded earlier stay out unless the layout includes them.
    nonisolated static func keepingExclusions(_ current: Set<String>, in new: Grid, installed: [InstalledApp] = []) -> Grid {
        var new = new
        new.removedBundleIDs.formUnion(current)
        let included = new.allApps.map { InstalledApp(bundleID: $0.bundleID, path: $0.path, name: $0.name) }
        // Including one copy turns a bundle-wide exclusion into exclusions for the other
        // known copies, just as Choose Apps does. Clearing the bundle ID alone revives them.
        new.setExcluded(include: included, exclude: [], among: installed + included)
        return new
    }

    func handleUndoShortcut(_ modifiers: NSEvent.ModifierFlags) {
        showingSpringCleaning = false
        modifiers.contains(.shift) ? redo() : undo()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(grid)
        restore(previous)
        tourDid(.undid)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(grid)
        restore(next)
    }

    func restore(_ snapshot: Grid) {
        let old = grid
        grid = snapshot
        afterChange(from: old)
        showChange(from: old)
        // The snapshot predates later scans; bring it up to date with the disk.
        reconcile()
    }

    /// After an undo or redo, goes to a page it brought back (a deleted page, one a move
    /// emptied), else to the page it changed when the page shown is untouched, so the step is seen.
    func showChange(from old: Grid) {
        guard query.isEmpty, grid.pages.indices.contains(currentPage) else { return }
        let before = Dictionary(old.pages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let back = grid.pages.indices.filter { before[grid.pages[$0].id] == nil }
        let changed = grid.pages.indices.filter { before[grid.pages[$0].id] != grid.pages[$0] }
        let target = back.contains(currentPage) ? nil
            : back.first ?? (changed.contains(currentPage) ? nil : changed.first)
        guard let page = target else { return }
        if openFolderID != nil { closeFolder() }
        goToPage(page)
    }

    func afterChange(from old: Grid) {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        // A slot can now hold a different app after a scan, removal or sort. Remember
        // the focused item's identity before adjusting pages and folder visibility.
        let focusedID: UUID? = focusIndex.flatMap { i in
            let ids: [UUID]
            if !query.isEmpty {
                ids = rankedResults(in: old, query: query, panes: prefs.searchSettingsPanes)
                    .dropFirst(SearchLayout.pageStart(searchPage, grid: old))
                    .prefix(SearchLayout.capacity(page: searchPage, grid: old)).map(\.id)
            } else if let id = openFolderID, let folder = old.folder(id) {
                ids = folder.items.map(\.id)
            } else {
                ids = old.pages.indices.contains(currentPage) ? old.pages[currentPage].items.map(\.id) : []
            }
            return ids.indices.contains(i) ? ids[i] : nil
        }
        // The page shown stays the same page when pages before it come or go (a rescan
        // emptying one), not whichever now has its number.
        if old.pages.indices.contains(currentPage) {
            let pageIndex = { (id: UUID) in self.grid.pages.firstIndex { $0.id == id } }
            if let p = pageIndex(old.pages[currentPage].id) {
                currentPage = p
            } else {
                // The page shown went (its last items removed): back to the one before it, as
                // deleting a page does, with focus on its last item rather than whichever item
                // now has the focused one's number.
                currentPage = old.pages[..<currentPage].reversed().lazy.compactMap { pageIndex($0.id) }.first ?? 0
                // An open folder that went with the page has no slot left to return to either.
                if focusIndex != nil, query.isEmpty, openFolderID.map({ grid.folder($0) == nil }) ?? true { focusIndex = Int.max }
            }
        }
        currentPage = min(currentPage, grid.pages.count - 1)
        // The open folder's slot on its page, when it went (its last item removed): the focus
        // inside it lands there, on the item that took its place.
        var vanishedFolderSlot: Int?
        if let id = openFolderID {
            if grid.folder(id) != nil, let location = grid.locate(id) {
                // An insertion or restoration can spill the open folder onto another page.
                // Keep its background and the focus returned on closing with its icon.
                currentPage = location.page
            } else {
                if let location = old.locate(id), location.folderIndex == nil,
                   let p = grid.pages.firstIndex(where: { $0.id == old.pages[location.page].id }) {
                    currentPage = p
                    vanishedFolderSlot = location.index
                }
                openFolderID = nil
            }
        }
        // A folder that lost its last page's apps shrinks; don't leave the view on a page it no longer has.
        if let f = openFolder {
            folderPage = max(0, min(folderPage, FolderLayout.pageCount(apps: f.items.count, grid: grid) - 1))
        }
        if !query.isEmpty {
            searchPage = min(searchPage, searchPageCount - 1)
            if let focusedID, let index = allSearchResults.firstIndex(where: { $0.id == focusedID }) {
                searchPage = SearchLayout.page(of: index, grid: grid)
                focusIndex = index - SearchLayout.pageStart(searchPage, grid: grid)
            }
        }
        if let i = focusIndex {
            let ids = !query.isEmpty ? searchResults.map(\.id) : openFolder?.items.map(\.id) ?? currentItems.map(\.id)
            // Keep the same item when it is still in this view. If it left, focus the
            // item taking its slot, or the last item when the view became shorter.
            focusIndex = ids.isEmpty ? nil : focusedID.flatMap { ids.firstIndex(of: $0) } ?? min(vanishedFolderSlot ?? i, ids.count - 1)
            // Insertions and removals can move the focused app across a folder page
            // boundary too, even when the grid dimensions haven't changed.
            if query.isEmpty, openFolder != nil, let focusIndex {
                folderPage = focusIndex / FolderLayout.perPage(grid)
            }
        }
        pruneSelection()
        trackLastUse()
    }

    /// Keep selections inside folders only while that folder is visible (or hidden by search).
    func pruneSelection() {
        selection = selection.filter { id in
            guard let loc = grid.locate(id) else { return false }
            // Undo or loading can put a selected top-level app inside a closed folder.
            // Keep folder selections only where they can be seen, or while a search
            // temporarily hides that folder. A drag manages its selection after the drop.
            guard !drag.active, loc.folderIndex != nil else { return true }
            let folderID = grid.pages[loc.page].items[loc.index].id
            return folderID == openFolderID || (!query.isEmpty && folderID == folderBeforeSearch?.id)
        }
    }
}
