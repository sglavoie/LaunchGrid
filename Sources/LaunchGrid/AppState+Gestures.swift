import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    static let mergeDwell: TimeInterval = 0.4
    static let edgeDwell: TimeInterval = 0.6
    static let reorderDwell: TimeInterval = 0.18

    /// Drag motion (lifts, gap shifts, merge highlights) and the long-press into edit mode; none
    /// with Reduce Motion, so icons change place without sliding.
    static func dragMotion(_ animation: Animation) -> Animation? {
        Motion.reduced ? nil : animation
    }

    var pageLayout: GridLayout {
        GridLayout(size: drag.pagerFrame.size, rows: grid.rows, columns: grid.columns, maxCellAspect: GridLayout.pageCellAspect)
    }

    /// The grid size that suits the display the grid is on (`GridLayout.suggestedSize`): from
    /// the pages' measured area, or before the grid has shown, the screen less the bar above
    /// the pages, the dots below them and the margins beside them.
    var suggestedGridSize: (rows: Int, columns: Int) {
        var area = drag.pagerSize
        if area.width <= 0 || area.height <= 0, let screen = BackgroundPicture.screen(screenID) {
            let frame = prefs.windowMode == .fullScreen ? screen.frame : screen.visibleFrame
            // As measured on a full-screen grid: the bar, title line, dots and their padding
            // take about 290 points of the height (with the menu bar), the margins 96 of the width.
            area = CGSize(width: frame.width - 96, height: frame.height - 290)
        }
        return GridLayout.suggestedSize(forPageArea: area)
    }

    var pageIconSize: CGFloat { pageLayout.iconSize(scale: prefs.iconScale, labels: prefs.showLabels) }

    /// Where the search results on the page shown are (`SearchLayout`).
    var searchLayout: SearchLayout {
        let labels = prefs.showLabels && pageLayout.labelsFit(iconSize: pageIconSize)
        return SearchLayout(grid: pageLayout, count: searchResults.count, hero: searchPage == 0,
                            minRowHeight: SearchLayout.minRowHeight(iconSize: pageIconSize, labels: labels),
                            captionRoom: labels ? SearchLayout.captionHeight(iconSize: pageIconSize) : 0)
    }

    var folderIconSize: CGFloat { folderIconSize(folderLayout) }

    /// As on the page, at least 24 points (the page's can be smaller in a dense grid in a small
    /// window, where the folder has more room), unless the folder's own cells are smaller still.
    func folderIconSize(_ layout: GridLayout) -> CGFloat {
        min(max(pageIconSize, 24), layout.iconSize(scale: prefs.iconScale, labels: prefs.showLabels))
    }

    /// Centre of the icon in cell `index` of the page, or of the open folder's page shown.
    func iconCenter(_ index: Int, inFolder: Bool) -> CGPoint {
        inFolder ? folderLayout.iconCenter(index, iconSize: folderIconSize, labels: prefs.showLabels)
            : pageLayout.iconCenter(index, iconSize: pageIconSize, labels: prefs.showLabels)
    }

    var folderLayout: GridLayout {
        GridLayout(size: drag.folderGridFrame.size,
                   rows: FolderLayout.rows(apps: openFolder?.items.count ?? 0, grid: grid),
                   columns: FolderLayout.columns(apps: openFolder?.items.count ?? 0, grid: grid))
    }

    /// Items of a page as displayed during a drag: dragged ones removed.
    func remainingItems(page: Int) -> [GridItem] {
        guard grid.pages.indices.contains(page) else { return [] }
        let items = grid.pages[page].items
        return drag.active ? items.filter { !drag.ids.contains($0.id) } : items
    }

    /// Members of the open folder as displayed during a drag: dragged ones removed.
    func remainingFolderItems() -> [FolderMember] {
        guard let f = openFolder else { return [] }
        return drag.active ? f.items.filter { !drag.ids.contains($0.id) } : f.items
    }

    /// The open folder's pages as shown: during a drag from it, the members left plus the gap
    /// the dragged ones go into, so several dragged at once don't count as more pages.
    var shownFolderPageCount: Int {
        guard let f = openFolder else { return 0 }
        guard drag.active, case .folder(f.id) = drag.source else { return FolderLayout.pageCount(apps: f.items.count, grid: grid) }
        return FolderLayout.pageCount(apps: remainingFolderItems().count + 1, grid: grid)
    }

    /// Whether the pager shows an extra empty page to drop onto.
    var showsVirtualPage: Bool { drag.active && currentPage >= grid.pages.count }

    // MARK: Gesture entry points

    func dragChanged(start: CGPoint, location: CGPoint) {
        if debugDrag { NSLog("drag changed start=\(start) loc=\(location) active=\(drag.active) gap=\(String(describing: drag.gap)) cand=\(String(describing: drag.candidate)) merge=\(String(describing: drag.mergeTarget)) pager=\(drag.pagerFrame)") }
        if let abandoned = drag.abandonedStart {
            if abandoned == start { return }
            drag.abandonedStart = nil // A new gesture: its end event never arrived.
        }
        if drag.decided && start != drag.gestureStart {
            // A new gesture while the last one is still decided: its end never arrived.
            // Finish cancellation before hit-testing again: leave any temporary page,
            // reopen the source folder and apply scans deferred by the abandoned drag.
            cancelDrag()
            drag.abandonedStart = nil // This event already belongs to the new gesture.
            swipeOffset = 0
        }
        if !drag.decided {
            drag.decided = true
            drag.gestureStart = start
            if !beginItemDrag(at: start) {
                drag.panning = canPan && drag.pagerFrame.contains(start)
                drag.panPage = currentPage
            }
        }
        if drag.panning {
            // A search, an open folder or a rename started mid-pan (from the keyboard) ends the
            // pan, as it ends a trackpad swipe: the pages behind them stay where they were.
            // So does a page turned meanwhile, which the release would otherwise turn again.
            guard panContinues else { abandonPan(); return }
            swipeOffset = swipeOffset(for: location.x - start.x, width: drag.pagerFrame.width)
            return
        }
        guard drag.active else { return }
        drag.location = location
        updateTargets()
    }

    func dragEnded(start: CGPoint, location: CGPoint, predicted: CGPoint) {
        if debugDrag { NSLog("drag ended loc=\(location) active=\(drag.active) gap=\(String(describing: drag.gap)) merge=\(String(describing: drag.mergeTarget))") }
        if drag.abandonedStart == start {
            drag.abandonedStart = nil
            return
        }
        // A previous gesture can end after a new one has started. Its release must not
        // drop (or reset) the new drag at the old gesture's pointer position.
        guard drag.decided, drag.gestureStart == start else { return }
        defer {
            drag.reset()
            dragFinished()
        }
        if drag.panning {
            guard panContinues else { abandonPan(); return }
            let w = max(drag.pagerFrame.width, 1)
            let dx = location.x - start.x, flick = predicted.x - start.x
            withAnimation(Self.pageAnimation) {
                // Through goToPage, which keeps keyboard focus on the new page.
                // Commit a long swipe by distance; a short one can turn by momentum.
                // A reversal can put those in opposite directions, so choose only one.
                if abs(dx) > w * 0.18 {
                    goToPage(currentPage + (dx < 0 ? 1 : -1))
                } else if abs(flick) > w * 0.5 {
                    goToPage(currentPage + (flick < 0 ? 1 : -1))
                }
                swipeOffset = 0
            }
            return
        }
        guard drag.active else { return }
        // The release may be beyond the last movement event. Recheck both the insertion
        // gap and any armed merge before committing to where the icon actually landed.
        drag.location = location
        updateTargets()
        drop()
    }

    /// Whether dragging empty space turns pages: not over a search, an open folder, a rename or
    /// the Keyboard Shortcuts panel.
    var canPan: Bool { query.isEmpty && openFolder == nil && textEdit == nil && !panelUp }

    /// Whether the pan under way can go on: nothing it can't pan over opened, and the page it
    /// moves is still the one it started on.
    var panContinues: Bool { canPan && currentPage == drag.panPage }

    /// Ends a pan without turning the page; the rest of the gesture does nothing.
    func abandonPan() {
        drag.panning = false
        guard swipeOffset != 0 else { return }
        withAnimation(Self.pageAnimation) { swipeOffset = 0 }
    }

}
