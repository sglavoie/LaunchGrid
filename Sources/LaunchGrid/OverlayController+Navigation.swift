import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension OverlayController {
    func moveFocus(_ code: Int) {
        let count = focusableCount
        let cols = state.grid.columns
        guard count > 0 else {
            // Pages are hidden behind search results, even when there are none.
            guard state.query.isEmpty else { return }
            let before = state.currentPage
            if code == kVK_LeftArrow { state.flipPage(-1) }
            if code == kVK_RightArrow { state.flipPage(1) }
            // Arrowed onto this empty page from an item: carry on to the next page's nearest item.
            let next = focusableCount
            if arrowedOntoEmptyPage, state.openFolder == nil, state.currentPage != before, next > 0 {
                state.focusIndex = code == kVK_LeftArrow ? next - 1 : 0
                arrowedOntoEmptyPage = false
            }
            return
        }
        arrowedOntoEmptyPage = false
        guard let i = state.focusIndex else {
            // First arrow press: ←/→ flip pages, ↑/↓ start focusing.
            switch code {
            case kVK_LeftArrow where state.query.isEmpty && state.openFolder == nil: state.flipPage(-1)
            case kVK_RightArrow where state.query.isEmpty && state.openFolder == nil: state.flipPage(1)
            default: state.focusIndex = 0
            }
            if state.openFolder != nil {
                // Start on the folder page being shown.
                state.focusIndex = min(state.folderPage * FolderLayout.perPage(state.grid), count - 1)
            }
            return
        }
        var next = i
        switch code {
        case kVK_LeftArrow: next = i - 1
        case kVK_RightArrow: next = i + 1
        case kVK_UpArrow: next = i - cols
        case kVK_DownArrow: next = i + cols
        default: break
        }
        let paging = state.openFolder == nil
        if paging && (next < 0 || next >= count) && (code == kVK_LeftArrow || code == kVK_RightArrow) {
            let before = state.query.isEmpty ? state.currentPage : state.searchPage
            state.flipPage(code == kVK_LeftArrow ? -1 : 1)
            let after = state.query.isEmpty ? state.currentPage : state.searchPage
            if after != before {
                let count = state.query.isEmpty ? state.currentItems.count : state.searchResults.count
                // An empty page has nothing to focus, so its own menu (⌃Return) can open; the
                // next arrow carries on from it.
                state.focusIndex = count == 0 ? nil : (code == kVK_LeftArrow ? count - 1 : 0)
                arrowedOntoEmptyPage = count == 0
            }
            return
        }
        if !state.query.isEmpty, code == kVK_UpArrow || code == kVK_DownArrow {
            // Results stand in centred rows of different lengths, the top hit alone on the
            // first: ↑/↓ go to the nearest result across in the row above or below.
            if let target = state.searchLayout.vertical(from: i, by: code == kVK_UpArrow ? -1 : 1) {
                state.focusIndex = target
            }
            return
        }
        if code == kVK_UpArrow || code == kVK_DownArrow {
            // Past the top or bottom row, stay put. ↓ from a row above a short last row
            // lands on the last item.
            if next < 0 || (next >= count && i / cols == (count - 1) / cols) { return }
        }
        state.focusIndex = max(0, min(next, count - 1))
        if state.openFolder != nil, let f = state.focusIndex {
            // Keep the focused app on screen in a folder with several pages.
            let page = f / FolderLayout.perPage(state.grid)
            if page != state.folderPage { state.flipPage(page - state.folderPage) }
        }
    }

    /// ⌥ + arrow in edit mode: moves the focused item one slot, together with the rest of the
    /// selection when it's part of one. ←/→ past either end of a page carry it onto the
    /// neighbouring page (a new one after the last); in an open folder it stays in the folder.
    func moveFocusedItem(_ code: Int) {
        guard let i = state.focusIndex, let id = focusedID else { return }
        let folder = state.openFolder
        let pool = folder?.itemIDs ?? state.currentItems.map(\.id)
        // Selected items elsewhere stay put: only the ones here move, in their order.
        let ids = state.targets(for: id).filter(pool.contains)
        let lead = ids.firstIndex(of: id) ?? 0
        let rest = pool.count - ids.count
        let cols = state.grid.columns
        let horizontal = code == kVK_LeftArrow || code == kVK_RightArrow
        let step = switch code {
        case kVK_LeftArrow: -1
        case kVK_RightArrow: 1
        case kVK_UpArrow: -cols
        default: cols
        }
        // Where the moved items start among the others, so the focused one lands a step on.
        var at = i - lead + step
        // ↓ from a row above a short last row goes to the end, as plain ↓ moves focus there.
        if code == kVK_DownArrow, at > rest, i / cols < (pool.count - 1) / cols { at = rest }
        if let folder {
            guard at >= 0, at <= rest else { return }
            state.apply { $0.addToFolder(ids, folder: folder.id, at: at) }
        } else if at >= 0, at <= rest {
            let page = state.currentPage
            state.apply { $0.move(ids, toPage: page, at: at) }
        } else if horizontal {
            let page = state.currentPage + step
            // Nothing before the first page; a new page after the last only if one is left behind.
            guard page >= 0, page < state.grid.pages.count || rest > 0 else { return }
            state.apply { g in
                if page >= g.pages.count { g.addPage() }
                let end = g.pages[page].items.count
                g.removingEmptiedPages { $0.move(ids, toPage: page, at: step < 0 ? end : 0) }
            }
        } else {
            return // past the top or bottom row
        }
        // Follow the focused item wherever it went, spills and emptied pages included.
        guard let loc = state.grid.locate(id) else { return }
        if let fi = loc.folderIndex {
            state.focusIndex = fi
            let page = fi / FolderLayout.perPage(state.grid)
            if page != state.folderPage { state.flipPage(page - state.folderPage) }
        } else {
            state.goToPage(loc.page)
            state.focusIndex = loc.index
        }
    }

    /// ⌃Return: the focused item's context menu, as a right-click on it would show; with
    /// nothing focused, the page menu.
    func showFocusedMenu() {
        guard let i = state.focusIndex else { return showPageMenu() }
        let item: GridItem
        let center: CGPoint
        if !state.query.isEmpty {
            guard let match = state.searchResults[safe: i] else { return }
            item = match.item
            let c = state.searchLayout.center(i), f = state.drag.pagerFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        } else if let folder = state.openFolder {
            guard let member = folder.items[safe: i] else { return }
            item = member.gridItem
            let c = state.iconCenter(i - state.folderPage * FolderLayout.perPage(state.grid), inFolder: true)
            let f = state.drag.folderGridFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        } else {
            guard let found = state.currentItems[safe: i] else { return }
            item = found
            let c = state.iconCenter(i, inFolder: false), f = state.drag.pagerFrame
            center = CGPoint(x: f.minX + c.x, y: f.minY + c.y)
        }
        popUp(MenuEntry.item(item, state: state), at: center)
    }

    /// ⇧⌃Return: the ⋯ menu, under its button.
    func showPageMenu() {
        let b = state.drag.menuButtonFrame
        popUp(MenuEntry.page(state: state), at: CGPoint(x: b.minX, y: b.maxY + 4))
    }

    /// Shows a menu at `point`, in root coordinates.
    func popUp(_ entries: [MenuEntry], at point: CGPoint) {
        guard let host else { return }
        // Root coordinates start below the title bar in Window mode, and run from the top left;
        // the hosting view's may not.
        let origin = state.drag.rootOrigin
        let point = CGPoint(x: point.x + origin.x, y: point.y + origin.y)
        let local = host.isFlipped ? point : NSPoint(x: point.x, y: host.bounds.height - point.y)
        MenuEntry.nsMenu(entries).popUp(positioning: nil, at: local, in: host)
    }

    func activateFocused() {
        if !state.query.isEmpty {
            // An answer comes before the results: Return copies it, ↓ moves on to them.
            if state.focusIndex == nil, state.searchAnswer != nil { return state.copyAnswer() }
            let results = state.searchResults
            if let match = results[safe: state.focusIndex ?? 0] {
                state.activateResult(match)
            } else if results.isEmpty, let action = state.noResultSuggestions.first {
                // Nothing found: the first suggestion runs with what was typed.
                state.run(action, argument: state.query.trimmingCharacters(in: .whitespaces))
            }
            return
        }
        guard let i = state.focusIndex else { return }
        if let f = state.openFolder {
            if let member = f.items[safe: i] { state.activate(member.gridItem) }
        } else if let item = state.currentItems[safe: i] {
            state.activate(item)
        }
    }

    func handleScroll(_ event: NSEvent) -> NSEvent? {
        // A swipe that ends where it's no longer followed (a search typed, a rename or a drag
        // begun meanwhile) would leave the page part-way: it goes back.
        let ending = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        // The rename card edits the page it opened on: don't turn pages behind it, nor behind
        // the Keyboard Shortcuts panel, whose own list scrolls.
        guard let panel, event.window === panel, isVisible, !state.drag.active, state.textEdit == nil, !state.panelUp else {
            // The rest of a gesture that was blocked doesn't turn pages once the block lifts.
            if !event.phase.isEmpty { swipeAbandoned = !ending }
            if ending, event.window === panel { settleSwipe() }
            return event
        }
        let searching = !state.query.isEmpty
        let target: SwipeTarget = searching ? .search : state.openFolderID.map { .folder($0) } ?? .grid
        // If a search began during a swipe of the grid, finish that gesture without
        // carrying its accumulated movement into the search results.
        if searching && (state.swipeOffset != 0 || state.folderSwipeOffset != 0) {
            settleSwipe()
            return nil
        }
        let width = max(state.drag.pagerFrame.width, 1)
        if !event.phase.isEmpty || !event.momentumPhase.isEmpty {
            // Trackpad: the pager follows the fingers, then snaps.
            if !event.momentumPhase.isEmpty { return nil }
            if event.phase.contains(.began) {
                scrollAccumulator = 0
                scrollIsVertical = nil
                swipeTarget = target
                swipeAbandoned = false
            } else if swipeAbandoned || (swipeTarget != nil && swipeTarget != target) {
                if !swipeAbandoned { settleSwipe() }
                swipeAbandoned = !ending
                if ending { swipeTarget = nil }
                return nil
            }
            // Up and down turns pages too, as the mouse wheel does: down for the next one.
            if scrollIsVertical == nil, event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 {
                scrollIsVertical = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX)
            }
            scrollAccumulator += scrollIsVertical == true ? event.scrollingDeltaY : event.scrollingDeltaX
            let inFolder = !searching && state.openFolder != nil
            if inFolder {
                state.folderSwipeOffset = state.swipeOffset(for: scrollAccumulator, width: max(state.drag.folderGridFrame.width, 1))
            } else if !searching {
                state.swipeOffset = state.swipeOffset(for: scrollAccumulator, width: width)
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
                let threshold = min(120, (inFolder ? max(state.drag.folderGridFrame.width, 1) : width) * 0.12)
                let flip = event.phase.contains(.cancelled) ? 0
                    : scrollAccumulator < -threshold ? 1 : scrollAccumulator > threshold ? -1 : 0
                if inFolder && flip != 0 {
                    // The folder shows one page at a time: the new one comes in where it is.
                    state.folderSwipeOffset = 0
                    state.flipPage(flip)
                    // A folder opened mid-swipe: the page behind it goes back too.
                    settleSwipe()
                } else {
                    withAnimation(AppState.pageAnimation) {
                        if flip != 0 { state.flipPage(flip) }
                        state.swipeOffset = 0
                        state.folderSwipeOffset = 0
                    }
                }
                scrollAccumulator = 0
                swipeTarget = nil
            }
            return nil
        }
        // Mouse wheel: one page per burst of notches, the first after a pause, so a wheel left
        // spinning freely turns one page, not one every so often while it spins.
        let delta = abs(event.scrollingDeltaY) > abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        let now = Date()
        defer { lastWheelEvent = now }
        guard abs(delta) > 0.5, now.timeIntervalSince(lastWheelEvent) > Self.wheelPause else { return nil }
        state.flipPage(delta < 0 ? 1 : -1)
        return nil
    }

    /// A pause in mouse-wheel events this long ends a burst.
    static let wheelPause: TimeInterval = 0.25

    /// Puts a part-way swipe back, page and folder.
    func settleSwipe() {
        scrollAccumulator = 0
        guard state.swipeOffset != 0 || state.folderSwipeOffset != 0 else { return }
        withAnimation(AppState.pageAnimation) {
            state.swipeOffset = 0
            state.folderSwipeOffset = 0
        }
    }
}
