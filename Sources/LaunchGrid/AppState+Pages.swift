import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    /// Click / Return on an item.
    /// - Parameter allApps: ⌥-click: a folder opens its apps instead, if it holds any.
    func activate(_ item: GridItem, allApps: Bool = false) {
        if allApps, case .folder(let f) = item, launchAllApps(inFolder: f.id) != nil { return }
        switch item {
        case .app(let a): launch(a)
        case .folder(let f): openFolder(f.id)
        case .action(let a):
            if let pane = SettingsPane.pane(for: a.id) { return openPane(pane) }
            if let command = AppCommand.command(for: a.id) { return perform(command) }
            run(a, argument: nil)
        }
    }

    func openFolder(_ id: UUID) {
        guard grid.folder(id) != nil, let page = grid.locate(id)?.page else { return }
        // An open menu can outlive a scan that moved the folder to another page.
        goToPage(page)
        // Animated by the folder layer (GridRootView), not `withAnimation`: see there.
        folderPage = 0
        focusIndex = nil
        peekFolderID = nil
        openFolderID = id
    }

    /// - Parameter restoringFocus: put keyboard focus back on the folder's cell (Esc).
    func closeFolder(restoringFocus: Bool = false) {
        let cell = restoringFocus ? openFolderID.flatMap { id in currentItems.firstIndex { $0.id == id } } : nil
        // Apps selected inside it would stay selected out of sight, for ⌫ or Group to act on
        // unseen. Not while they're being dragged out of it.
        if !drag.active, let folder = openFolder { selection.subtract(folder.items.map(\.id)) }
        openFolderID = nil // animated by the folder layer, as opening is
        focusIndex = cell
    }

    func goToPage(_ p: Int) {
        let clamped = max(0, min(p, grid.pages.count - 1))
        guard clamped != currentPage else { return }
        withAnimationIfShown { currentPage = clamped }
        clampFocus()
    }

    /// Keeps keyboard focus on an item shown: of the open folder, else of the page.
    func clampFocus() {
        let count = openFolder?.items.count ?? currentItems.count
        // An empty page or folder has nothing to focus, so its own menu (⌃Return) can open.
        focusIndex = count == 0 ? nil : focusIndex.map { min($0, count - 1) }
    }

    /// Keeps keyboard focus on the folder page being shown, in the same slot where there is one,
    /// so Return acts on what is seen and a drop doesn't send the view back to the focus's page.
    func keepFolderFocusOnShownPage() {
        guard let f = openFolder, let i = focusIndex, !f.items.isEmpty else { return }
        let perPage = FolderLayout.perPage(grid)
        if i / perPage != folderPage {
            focusIndex = min(folderPage * perPage + i % perPage, f.items.count - 1)
        }
    }

    func flipPage(_ delta: Int) {
        if !query.isEmpty {
            goToSearchPage(searchPage + delta)
        } else if let f = openFolder {
            let pages = FolderLayout.pageCount(apps: f.items.count, grid: grid)
            let p = max(0, min(folderPage + delta, pages - 1))
            if p == folderPage { return bounce(delta) }
            withAnimationIfShown { folderPage = p }
            keepFolderFocusOnShownPage()
        } else {
            let last = grid.pages.count - 1
            if !drag.active, delta != 0, currentPage + delta < 0 || currentPage + delta > last { return bounce(delta) }
            goToPage(currentPage + delta)
        }
    }

    /// Turning past the first or last page (a key, the wheel): the page gives a little that
    /// way and springs back, so it's clear there's no more. Not mid-swipe, nor with Reduce Motion.
    func bounce(_ delta: Int) {
        guard isShown, abs(delta) == 1, !bouncing, swipeOffset == 0, folderSwipeOffset == 0,
              let spring = Self.pageAnimation else { return }
        bouncing = true
        let give: CGFloat = delta < 0 ? 26 : -26
        let inFolder = openFolder != nil
        withAnimation(.easeOut(duration: 0.08)) {
            if inFolder { folderSwipeOffset = give } else { swipeOffset = give }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self else { return }
            withAnimation(spring) {
                // Only the bounce's own offset: a swipe started meanwhile keeps its own.
                if self.swipeOffset == give { self.swipeOffset = 0 }
                if self.folderSwipeOffset == give { self.folderSwipeOffset = 0 }
            }
            try? await Task.sleep(for: .milliseconds(250))
            self.bouncing = false
        }
        bounceCount += 1
    }

    /// The pager's offset for a swipe of `dx` on a pager `width` wide: at most 0.6 of a page,
    /// and past the first or last page only a little, giving way less the further it goes,
    /// as a scroll view's edge does.
    /// How far the pages (or the open folder's) follow a swipe of `dx`: with some resistance
    /// past either end.
    func swipeOffset(for dx: CGFloat, width: CGFloat) -> CGFloat {
        let width = max(width, 1)
        let (page, count) = openFolder.map { (folderPage, FolderLayout.pageCount(apps: $0.items.count, grid: grid)) }
            ?? (currentPage, grid.pages.count)
        let pastEnd = (dx > 0 && page == 0) || (dx < 0 && page >= count - 1)
        guard pastEnd else { return max(-width * 0.6, min(width * 0.6, dx)) }
        let reach = width * 0.2
        let give = (1 - 1 / (abs(dx) * 0.55 / reach + 1)) * reach
        return dx < 0 ? -give : give
    }

    /// ⌘A: everything shown, in the open folder or on the page, like ⌘-click without entering
    /// edit mode (clicks still open apps). A ⇧-click after it extends
    /// the selection instead of dropping part of an older range.
    func selectAll() {
        selection = Set(openFolder?.items.map(\.id) ?? currentItems.map(\.id))
        shiftRange = []
    }

    func toggleSelection(_ id: UUID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        selectionAnchor = id
        shiftRange = []
    }

    /// Shift-click: select the range on the current page from the anchor (the item last
    /// clicked), replacing the range the previous shift-click added.
    func extendSelection(to id: UUID) {
        let ids = (openFolder?.items.map(\.id)) ?? currentItems.map(\.id)
        guard let end = ids.firstIndex(of: id) else { return }
        let anchor = selectionAnchor.flatMap { selection.contains($0) ? ids.firstIndex(of: $0) : nil }
        // A new anchor starts a new range. The old page's range stays selected,
        // just like its individually selected items, when selecting across pages.
        if anchor == nil { shiftRange = [] }
        let start = anchor ?? ids.lastIndex { selection.contains($0) } ?? end
        // An anchor on another page (or removed since the last click) is no longer usable.
        // Remember the fallback too, so subsequent ranges can shrink towards it.
        selectionAnchor = ids[start]
        var kept = selection.subtracting(shiftRange)
        let range = Set(ids[min(start, end)...max(start, end)])
        let added = range.subtracting(kept)
        kept.formUnion(range)
        selection = kept
        shiftRange = added
    }

    /// The items an action on `id` applies to: the selection if `id` is part of it. Search
    /// results hide the selection, so there an action applies to `id` alone.
    func targets(for id: UUID) -> [UUID] {
        query.isEmpty && selection.contains(id) ? orderedSelection : [id]
    }

    /// Whether the selection is in view to act on; search results hide it.
    var selectionActionable: Bool { query.isEmpty && !selection.isEmpty }

    /// How many selected items aren't in view: on other pages (a selection can span them).
    var selectionOutOfView: Int {
        let perPage = FolderLayout.perPage(grid)
        let folderApps = openFolder?.items.dropFirst(folderPage * perPage).prefix(perPage).map(\.id) ?? []
        let shown = Set(folderApps + currentItems.map(\.id))
        return selection.subtracting(shown).count
    }

    var orderedSelection: [UUID] {
        // A folder's own apps follow it, so ones selected inside an open folder count too.
        grid.pages.flatMap { $0.items.flatMap { [$0.id] + ($0.folder?.itemIDs ?? []) } }.filter { selection.contains($0) }
    }

    func remove(_ ids: [UUID]) {
        let count = ids.count
        // Named when it's one, so it's clear which went (VoiceOver reads it out too).
        let name = count == 1 ? grid.item(ids[0])?.title : nil
        // A folder takes all it holds with it: say how many, as they leave the grid too.
        let folders = ids.compactMap { grid.item($0)?.folder }
        // Items also selected inside a selected folder are among its members already.
        let inFolders = Set(folders.flatMap(\.itemIDs))
        let loose = ids.filter { grid.item($0)?.folder == nil && !inFolders.contains($0) }.count
        let apps = folders.reduce(loose) { $0 + $1.items.count }
        let withActions = folders.contains { !$0.actions.isEmpty }
        let installed = self.installed
        // The tiles shrink away as the rest close up.
        withAnimation(isShown ? Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.82)) : nil) {
            apply { g in g.removingEmptiedPages { $0.remove(ids, installed: installed) } }
        }
        selection.subtract(ids)
        if !folders.isEmpty {
            showToast(withActions ? String(localized: "Removed \(apps) items — ⌘Z to undo")
                      : String(localized: "Removed \(apps) apps — ⌘Z to undo"), undoable: true)
        } else {
            showToast(count > 1 ? String(localized: "Removed \(count) items — ⌘Z to undo")
                      : name.map { String(localized: "Removed \($0) — ⌘Z to undo") } ?? String(localized: "Removed — ⌘Z to undo"), undoable: true)
        }
    }

    /// Moves to the page at `page`, or a new one past the last.
    func moveToPage(_ ids: [UUID], page: Int) {
        moveToPage(ids, pageID: grid.pages.indices.contains(page) ? grid.pages[page].id : nil)
    }

    /// Moves to the page with `pageID`, or a new one when it's nil. By ID, as a menu holding
    /// it can outlive pages a rescan removes; when that page is gone, nothing moves.
    func moveToPage(_ ids: [UUID], pageID: UUID?) {
        // Nothing left to move (a rescan removed it under an open menu): no blank page either.
        guard ids.contains(where: { grid.locate($0) != nil }) else { return }
        apply { g in
            let page: Int
            if let pageID {
                guard let p = g.pages.firstIndex(where: { $0.id == pageID }) else { return }
                page = p
            } else {
                page = g.addPage()
            }
            let count = g.pages[page].items.filter { !ids.contains($0.id) }.count
            g.removingEmptiedPages { $0.move(ids, toPage: page, at: count) }
        }
        // As with a drop: an unselected item moved alone leaves the selection as it was.
        if !selection.isDisjoint(with: ids) { selection.removeAll() }
    }

    /// Groups the selection into a folder where `anchor` is; without one, where the focused
    /// item is, if selected, else the first selected item on the page shown, so the folder
    /// opens where the person is looking.
    /// Whether `ids` can make a folder: apps, actions and folders on the grid all can.
    /// Search-only actions have no slot, so none of them can.
    func canGroup(_ ids: [UUID]) -> Bool {
        ids.allSatisfy { grid.locate($0) != nil }
    }

    func groupSelection(anchor: UUID? = nil) {
        let ids = orderedSelection
        guard selectionActionable, ids.count > 1, canGroup(ids) else { return }
        let name = GridBuilder.folderName(for: ids.compactMap { grid.item($0)?.app }.map { installedApp(for: $0) })
        let shown = openFolder?.itemIDs ?? currentItems.map(\.id)
        let focused = focusIndex.flatMap { shown.indices.contains($0) ? shown[$0] : nil }
        let onPage = currentItems.flatMap { [$0.id] + ($0.folder?.itemIDs ?? []) }
        let anchor = anchor ?? focused.flatMap { selection.contains($0) ? $0 : nil } ?? onPage.first(where: selection.contains)
        var newID: UUID?
        // Grouping can take the last item off another page; that page goes, as with a drag.
        apply { g in g.removingEmptiedPages { newID = $0.group(ids, name: name, anchor: anchor) } }
        selection.removeAll()
        guard let newID else { return }
        if isShown {
            Sounds.play(.folder)
            celebrate(.folder)
        }
        // Nothing selected on this page: show the folder's page, so it opens over its own.
        if let page = grid.locate(newID)?.page, page != currentPage { goToPage(page) }
        openFolder(newID)
    }

    /// Clears the search and closes the folder, so the page an action changes is the one in
    /// view: the ⋯ menu stays reachable over search results and an open folder.
    func bringPageForward() {
        query = ""
        if openFolder != nil { closeFolder() }
    }

    func newPage() {
        bringPageForward()
        var index = 0
        apply { index = $0.addPage(after: currentPage) }
        goToPage(index)
    }

    func deleteCurrentPage() {
        bringPageForward()
        let p = currentPage
        apply { $0.deletePage(p) }
        goToPage(p - 1)
    }

    /// A menu can outlive its page, or an auto-add that filled it. Only delete the empty
    /// page the menu offered; a different page must not inherit that action.
    func deleteEmptyPage(_ pageID: UUID) {
        guard grid.pages.count > 1, let page = grid.pages.firstIndex(where: { $0.id == pageID }),
              grid.pages[page].items.isEmpty else { return }
        goToPage(page)
        deleteCurrentPage()
    }

    func sortCurrentPage() {
        guard grid.pages.indices.contains(currentPage) else { return }
        sortPage(grid.pages[currentPage].id)
    }

    /// The page named by an open menu, even if a scan changed its index meanwhile.
    func sortPage(_ pageID: UUID) {
        guard let p = grid.pages.firstIndex(where: { $0.id == pageID }) else { return }
        bringPageForward()
        goToPage(p)
        apply { $0.sortPage(p, folders: prefs.folderPlacement) }
    }

    /// Applies a sort of every page from the first page: with the grid up, the tiles there move
    /// in a wave (`sortWave`), once the page has turned back to the first if it had to. `done`
    /// follows the change (at once, unless it waits for that turn).
    func sortWithWave(_ change: @escaping (inout Grid) -> Void, done: @escaping (Bool) -> Void) {
        let animate = isShown && !Motion.reduced
        let perform = { [self] in
            let before = gridGeneration
            if animate {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                    sortWave &+= 1
                    apply(change)
                }
            } else {
                apply(change)
            }
            goToPage(0)
            done(gridGeneration != before)
        }
        guard animate && currentPage != 0 else { return perform() }
        goToPage(0)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            perform()
        }
    }

    func sortEverything() {
        bringPageForward()
        let hadTitles = grid.pages.contains { $0.title != nil }
        sortWithWave({ [folders = prefs.folderPlacement] in $0.sortEverything(folders: folders) }) { [self] _ in
            // Re-flowing makes page titles meaningless, so they go; say so. Every app may have
            // moved: say how to get them back either way.
            showToast(hadTitles ? String(localized: "Sorted; page titles were cleared — ⌘Z to undo")
                      : String(localized: "Sorted everything — ⌘Z to undo"), undoable: true)
        }
    }

    /// Sorts every item by its icon's colour, as a spectrum across the pages: red to purple,
    /// then the grey icons by name. Icons not drawn yet are drawn first, as their colour is
    /// read from the drawing.
    func sortEverythingByColour() {
        Task { @MainActor in
            await drawIconsForColour(grid.pages.flatMap(\.items))
            bringPageForward()
            let hadTitles = grid.pages.contains { $0.title != nil }
            sortWithWave({ [folders = prefs.folderPlacement] in $0.sortEverythingByColour(folders: folders, hue: { $0.colourHue }) }) { [self] changed in
                guard changed else {
                    if tourStep == .sort { advanceTour() }
                    return
                }
                showToast(hadTitles ? String(localized: "Sorted by colour; page titles were cleared — ⌘Z to undo")
                          : String(localized: "Sorted by colour — ⌘Z to undo"), undoable: true)
                tourDid(.sorted)
            }
        }
    }

    func drawIconsForColour(_ items: [GridItem]) async {
        let paths = items.flatMap { $0.members.compactMap { if case .app(let a) = $0 { a.path } else { nil } } }.filter { IconProvider.shared.cached($0) == nil }
        await IconProvider.shared.renderAll(paths)
    }

    /// What Sort Everything does, for the questions asked before it where the grid is out of view.
    var sortEverythingDetail: String {
        switch prefs.folderPlacement {
        case .first: String(localized: "Apps and folders are sorted by name, folders first, and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        case .last: String(localized: "Apps and folders are sorted by name, folders last, and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        case .mixed: String(localized: "Apps and folders are sorted by name together and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        }
    }

    func beginRename(_ id: UUID) {
        guard let item = grid.item(id) else { return }
        let title = switch item {
        case .app: String(localized: "Rename App")
        case .folder: String(localized: "Rename Folder")
        case .action: String(localized: "Rename Action")
        }
        textEdit = TextEditRequest(target: .item(id), title: title, text: item.title)
    }

    func beginPageTitleEdit(_ page: Int) {
        guard grid.pages.indices.contains(page) else { return }
        beginPageTitleEdit(grid.pages[page].id)
    }

    func beginPageTitleEdit(_ pageID: UUID) {
        guard let page = grid.pages.firstIndex(where: { $0.id == pageID }) else { return }
        bringPageForward()
        textEdit = TextEditRequest(target: .pageTitle(pageID), title: String(localized: "Page Title"), text: grid.pages[page].title ?? "")
    }

    func commitTextEdit(_ text: String) {
        guard let edit = textEdit else { return }
        textEdit = nil
        switch edit.target {
        case .item(let id): apply { $0.rename(id, to: text) }
        case .pageTitle(let id):
            // The page may have gone meanwhile (its last app uninstalled): no other takes the title.
            guard let p = grid.pages.firstIndex(where: { $0.id == id }) else { return }
            apply { $0.setPageTitle(p, text) }
        }
    }

    func resize(rows: Int, columns: Int) {
        // Before the first layout only the size is kept, for the build: nothing to undo.
        guard hasGridFile else {
            var g = grid
            g.resize(rows: rows, columns: columns)
            grid = g
            return
        }
        apply { $0.resize(rows: rows, columns: columns) }
    }
}
