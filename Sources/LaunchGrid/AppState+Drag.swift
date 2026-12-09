import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Drag lifecycle

    func beginItemDrag(at start: CGPoint) -> Bool {
        guard query.isEmpty, textEdit == nil, !panelUp else { return false }
        var hit: UUID?
        var source = DragController.Source.page
        // Only start on the icon itself; elsewhere a drag swipes pages (or does nothing in a folder).
        // A little past the icon's edge, but short of its neighbours' gap, so a press between
        // icons still swipes.
        let reach = (openFolder == nil ? pageIconSize : folderIconSize) * 0.66
        func onIcon(_ local: CGPoint, _ center: CGPoint) -> Bool {
            abs(local.x - center.x) < reach && abs(local.y - center.y) < reach * 1.2
        }
        var center = CGPoint.zero
        if let folder = openFolder {
            let frame = drag.folderGridFrame
            let local = CGPoint(x: start.x - frame.minX, y: start.y - frame.minY)
            guard frame.contains(start), let cell = folderLayout.cellIndex(at: local) else { return false }
            let index = folderPage * FolderLayout.perPage(grid) + cell
            let c = iconCenter(cell, inFolder: true)
            guard folder.items.indices.contains(index), onIcon(local, c) else { return false }
            hit = folder.items[index].id
            source = .folder(folder.id)
            center = CGPoint(x: frame.minX + c.x, y: frame.minY + c.y)
        } else {
            let frame = drag.pagerFrame
            let local = CGPoint(x: start.x - frame.minX, y: start.y - frame.minY)
            guard frame.contains(start), let cell = pageLayout.cellIndex(at: local),
                  currentItems.indices.contains(cell) else { return false }
            let c = iconCenter(cell, inFolder: false)
            guard onIcon(local, c) else { return false }
            hit = currentItems[cell].id
            center = CGPoint(x: frame.minX + c.x, y: frame.minY + c.y)
        }
        guard let hit, let item = grid.item(hit) else { return false }
        // ⌥-dragged, outside edit mode: off the grid, to the Dock, a Finder window or another
        // app. The rest of this gesture is AppKit's.
        if NSEvent.modifierFlags.contains(.option), !editing, let url = fileURL(of: item), onDragOut(item, url) {
            drag.abandonedStart = start
            return true
        }
        // From an open folder only its own selected apps come along: the drop puts them back
        // in it, and items selected on the page would be pulled in (a folder dissolved).
        let pool = openFolder.map { Set($0.items.map(\.id)) }
        let ids = targets(for: hit).filter { pool?.contains($0) ?? true }
        drag.ids = ids
        drag.primary = item
        drag.source = source
        drag.location = start
        drag.grabOffset = CGSize(width: center.x - start.x, height: center.y - start.y)
        drag.edgeSide = 0
        drag.candidate = nil
        drag.mergeTarget = nil
        // The gap starts where the primary item was, among the remaining items.
        let siblings: [UUID] = openFolder?.itemIDs ?? currentItems.map(\.id)
        let before = siblings.prefix { $0 != hit }.filter { !ids.contains($0) }.count
        drag.gap = before
        withAnimation(Self.dragMotion(.spring(response: 0.25, dampingFraction: 0.8))) { drag.active = true }
        // Dragging several apps out of a folder can leave fewer pages than it had: don't stay
        // on one that is no longer shown (blank, with no page dot lit).
        if openFolder != nil {
            drag.sourceFolderPage = folderPage
            drag.sourceFolderFocus = focusIndex
            folderPage = min(folderPage, max(shownFolderPageCount - 1, 0))
        }
        // In the common modes: in the default mode alone it doesn't fire while the run loop
        // is in another (event tracking, a modal panel), and no dwell would ever complete.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        drag.timer = timer
        return true
    }

    var mergeAllowed: Bool {
        // Folders cannot go inside folders; apps and actions can.
        !drag.ids.contains { grid.item($0)?.folder != nil }
    }

    func updateTargets() {
        let p = drag.iconCenter
        if case .folder = drag.source, openFolder != nil {
            if drag.folderPanelFrame.insetBy(dx: -12, dy: -12).contains(p) {
                updateFolderGap(p)
                return
            }
            // Dragged out of the folder: close it and continue on the page.
            closeFolder()
            drag.gap = nil
            drag.pendingGap = nil
            drag.edgeSide = 0
        }
        updatePageTargets(p)
    }

    /// As on a page, the gap waits for the pointer to settle (`dragTick` moves it), unless
    /// `immediately`: after a folder page flips, it follows the pointer straight away.
    func updateFolderGap(_ p: CGPoint, immediately: Bool = false) {
        let frame = drag.folderGridFrame
        // Holding at the side of a folder with several pages flips its pages. The zone is
        // narrow and extends past the grid into the panel's margin. It stops short of an edge
        // icon's own slot (`edgeZone`), so a dense folder doesn't flip while one is held there.
        let edge = Self.edgeZone(min(36, frame.width * 0.05), cellWidth: folderLayout.cell.width)
        let side = p.x < frame.minX + edge ? -1 : (p.x > frame.maxX - edge ? 1 : 0)
        if side != drag.edgeSide {
            drag.edgeSide = side
            drag.edgeSince = Date()
        }
        let local = CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)
        guard let cell = folderLayout.cellIndex(at: local) else {
            drag.pendingGap = nil
            drag.edgeSide = 0
            return
        }
        let index = min(folderPage * FolderLayout.perPage(grid) + cell, remainingFolderItems().count)
        if index == drag.gap {
            drag.pendingGap = nil
        } else if immediately {
            drag.pendingGap = nil
            withAnimation(Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.66))) { drag.gap = index }
        } else if index != drag.pendingGap {
            drag.pendingGap = index
            drag.pendingGapSince = Date()
        }
    }

    /// How far in from the side of the grid holding a dragged icon flips the page: `preferred`,
    /// but ending `edgeSlotMargin` short of the centre of an icon in the first or last column.
    /// On a dense grid that centre is close to the side, and an icon picked up there (a drag
    /// moves it at least a few points) or aimed at that slot would otherwise flip page after
    /// page. Past the side of the grid always counts.
    nonisolated static func edgeZone(_ preferred: CGFloat, cellWidth: CGFloat) -> CGFloat {
        max(0, min(preferred, cellWidth / 2 - edgeSlotMargin))
    }
    nonisolated static let edgeSlotMargin: CGFloat = 16

    func updatePageTargets(_ p: CGPoint) {
        let frame = drag.pagerFrame
        let local = CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)
        let edge = Self.edgeZone(min(70, frame.width * 0.06), cellWidth: pageLayout.cell.width)
        let side = local.x < edge ? -1 : (local.x > frame.width - edge ? 1 : 0)
        if side != drag.edgeSide {
            drag.edgeSide = side
            drag.edgeSince = Date()
        }
        guard let cell = pageLayout.cellIndex(at: local) else {
            // Leaving the drop region also leaves its dwell targets. Otherwise the
            // timer can reorder or flip a page while the icon is above/below the grid.
            drag.pendingGap = nil
            drag.edgeSide = 0
            drag.candidate = nil
            if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
            return
        }
        let remaining = remainingItems(page: currentPage)
        let gap = drag.gap ?? remaining.count
        // Which item is displayed in this cell, given the gap shifts later items right.
        var shown: GridItem?
        if cell != gap {
            let r = cell < gap ? cell : cell - 1
            if remaining.indices.contains(r) { shown = remaining[r] }
        }
        let center = iconCenter(cell, inFolder: false)
        let radius = pageIconSize * 0.42
        let nearCenter = hypot(local.x - center.x, local.y - center.y) < radius
        if let shown, nearCenter, mergeAllowed {
            drag.pendingGap = nil
            if drag.candidate != shown.id {
                drag.candidate = shown.id
                drag.candidateSince = Date()
                if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
            }
            return
        }
        drag.candidate = nil
        if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
        let newGap = min(cell, remaining.count)
        if newGap == drag.gap {
            drag.pendingGap = nil
        } else if newGap != drag.pendingGap {
            drag.pendingGap = newGap
            drag.pendingGapSince = Date()
        }
    }

    func dragTick() {
        guard drag.active else { return }
        drag.settleTilt()
        let now = Date()
        if let g = drag.pendingGap, now.timeIntervalSince(drag.pendingGapSince) > Self.reorderDwell {
            drag.pendingGap = nil
            withAnimation(Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.66))) { drag.gap = g }
            Haptics.perform(.alignment)
        }
        if let c = drag.candidate, drag.mergeTarget != c, now.timeIntervalSince(drag.candidateSince) > Self.mergeDwell {
            withAnimation(Self.dragMotion(.spring(response: 0.25, dampingFraction: 0.7))) { drag.mergeTarget = c }
            Haptics.perform(.levelChange)
        }
        guard drag.edgeSide != 0 else { return }
        // An icon in the edge column reaches into the edge zone: while the pointer rests on
        // one to merge, the edge dwell waits and starts over once it moves off.
        if drag.candidate != nil || drag.mergeTarget != nil {
            drag.edgeSince = now
            return
        }
        if let folder = openFolder {
            guard case .folder(folder.id) = drag.source, now.timeIntervalSince(drag.edgeSince) > Self.edgeDwell else { return }
            drag.edgeSince = now
            let pages = shownFolderPageCount
            let target = folderPage + drag.edgeSide
            guard target >= 0, target < pages else { return }
            // As with a page-dot click, keyboard focus must follow the page now shown.
            flipPage(target - folderPage)
            Haptics.perform(.generic)
            // The gap follows the pointer onto the new page.
            drag.pendingGap = nil
            updateFolderGap(drag.iconCenter, immediately: true)
            return
        }
        if now.timeIntervalSince(drag.edgeSince) > Self.edgeDwell {
            drag.edgeSince = now
            let target = currentPage + drag.edgeSide
            // Past the last page there is one empty page to drop onto.
            let last = grid.pages.count - (remainingItems(page: grid.pages.count - 1).isEmpty ? 1 : 0)
            guard target >= 0, target <= last else { return }
            drag.candidate = nil
            drag.mergeTarget = nil
            withAnimation(Self.pageAnimation) {
                currentPage = target
                drag.gap = nil
                drag.pendingGap = nil
            }
            Haptics.perform(.generic)
            // As `goToPage` does: focus past this page's end would make ← turn the page back.
            clampFocus()
        }
    }

    /// After a drop: the icon glides from where it was let go into its place, which stays empty
    /// until it's there, or shrinks into the folder it joined. None with Reduce Motion.
    func land(_ item: GridItem?, count: Int, from: CGPoint, ids: [UUID], merged: UUID?, changed: Bool) {
        guard let item, isShown, Self.dragMotion(.default) != nil, let loc = grid.locate(item.id) else { return }
        let size = openFolder != nil ? folderIconSize : pageIconSize
        if let folder = openFolder, loc.folderIndex != nil {
            // Into its place in the open folder, when that's on the folder page shown.
            let perPage = FolderLayout.perPage(grid)
            guard let index = folder.itemIDs.firstIndex(of: item.id), index / perPage == folderPage else { return }
            let local = iconCenter(index - folderPage * perPage, inFolder: true)
            let frame = drag.folderGridFrame
            landing = Landing(item: item, count: count, from: from, to: CGPoint(x: frame.minX + local.x, y: frame.minY + local.y),
                              size: size, endScale: 1, hides: Set(ids))
        } else if openFolder == nil, loc.page == currentPage {
            // Onto the page: into the tile it now is, or the folder it went into.
            let index = loc.index
            let local = iconCenter(index, inFolder: false)
            let frame = drag.pagerFrame
            let into = loc.folderIndex != nil
            landing = Landing(item: item, count: count, from: from, to: CGPoint(x: frame.minX + local.x, y: frame.minY + local.y),
                              size: size, endScale: into ? 0.3 : 1, hides: into ? [] : Set(ids))
        } else {
            return
        }
        if merged != nil, changed {
            Haptics.perform(.levelChange)
            Sounds.play(.folder)
        } else if changed {
            Sounds.play(.drop)
        }
        if let l = landing {
            Landing.last = "\(l.item.title) from \(Int(l.from.x)),\(Int(l.from.y)) to \(Int(l.to.x)),\(Int(l.to.y)) scale \(l.endScale) hides \(l.hides.count)"
        }
        let id = landing?.id
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Landing.duration * 1000) + 40))
            if self?.landing?.id == id { self?.landing = nil }
        }
    }

    /// ⌘1…9 during a drag: show another page; the gap is found again there.
    func dragGoToPage(_ p: Int) {
        guard drag.active, openFolder == nil else { return }
        drag.candidate = nil
        drag.mergeTarget = nil
        drag.pendingGap = nil
        drag.gap = nil
        goToPage(p)
    }

    func folderCount(_ g: Grid) -> Int {
        g.pages.reduce(0) { $0 + $1.items.filter { $0.folder != nil }.count }
    }

    func drop() {
        let ids = drag.ids
        let before = grid
        let merged = drag.mergeTarget
        let released = drag.iconCenter
        let primary = drag.primary
        let count = ids.count
        defer {
            land(primary, count: count, from: released, ids: ids, merged: merged, changed: grid != before)
            if folderCount(grid) > folderCount(before) { celebrate(.folder) }
        }
        let page = currentPage
        // Emptying the source page removes it, which shifts later pages; follow the target by ID.
        let pageID = grid.pages.indices.contains(page) ? grid.pages[page].id : nil
        if let target = drag.mergeTarget, let targetItem = grid.item(target) {
            switch targetItem {
            case .folder(let f):
                // Apps dragged out of this folder and dropped back on it stay where they were,
                // rather than moving to its end as if newly added.
                let adding = ids.filter { !f.itemIDs.contains($0) }
                if !adding.isEmpty {
                    apply { g in g.removingEmptiedPages { $0.addToFolder(adding, folder: f.id) } }
                    showToast(String(localized: "Added to \(f.name)"))
                }
            case .app, .action:
                // An app or action dropped on an app or action: a new folder, named for the
                // apps' category ("New Folder" when there are none or they differ).
                let apps = ([target] + ids).compactMap { grid.item($0)?.app }
                let name = GridBuilder.folderName(for: apps.map { installedApp(for: $0) })
                apply { g in g.removingEmptiedPages { $0.group([target] + ids, name: name, anchor: target) } }
            }
        } else if case .folder(let fid) = drag.source, openFolderID == fid {
            let gap = drag.pendingGap ?? drag.gap ?? remainingFolderItems().count
            let shown = folderPage
            apply { $0.addToFolder(ids, folder: fid, at: gap) }
            // Stay on the folder page dropped onto, not the one the keyboard focus is on (the
            // drag can have left fewer pages); focus comes along, as turning a page brings it.
            if let f = openFolder {
                folderPage = min(shown, FolderLayout.pageCount(apps: f.items.count, grid: grid) - 1)
                keepFolderFocusOnShownPage()
            }
        } else {
            // A drop right after moving counts, even if the pointer hadn't settled yet. Released on
            // an icon before a merge armed, it takes that icon's slot, as just beside it would.
            let remaining = remainingItems(page: page)
            let shownGap = drag.gap ?? remaining.count
            let onIcon = drag.candidate.flatMap { id in remaining.firstIndex { $0.id == id } }
                .map { $0 < shownGap ? $0 : $0 + 1 }
            let gap = drag.pendingGap ?? onIcon ?? drag.gap ?? remaining.count
            apply { g in g.removingEmptiedPages { $0.move(ids, toPage: page, at: gap) } }
        }
        // The selection is done with once it was moved, or something was dropped on one of it.
        // An unselected app dragged alone, or a ⌘-click that slipped into a drag and landed
        // where it started, leaves it as it was.
        if grid != before && (!selection.isDisjoint(with: ids) || merged.map(selection.contains) == true) {
            selection.removeAll()
        }
        // Stay on the page dropped onto. A drop on the extra empty page created a new one;
        // find it through the dropped item.
        if let pageID, let i = grid.pages.firstIndex(where: { $0.id == pageID }) {
            currentPage = i
        } else if let first = ids.first, let loc = grid.locate(first) {
            currentPage = loc.page
        }
        currentPage = min(currentPage, grid.pages.count - 1)
    }
}
