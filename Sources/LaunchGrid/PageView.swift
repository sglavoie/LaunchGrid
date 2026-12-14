import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Pager

struct Pager: View {
    @Environment(AppState.self) var state
    /// The page shown before the last change, kept until its slide has finished.
    @State var settledPage: Int?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let count = state.grid.pages.count + (state.showsVirtualPage ? 1 : 0)
            // Only pages near the current one are rendered, plus, while a jump (⌘5, a page
            // dot) slides, every page it passes over, so it never slides across blank pages.
            // From the page before the latest change only: flips in a row (a drag held at the
            // edge, Tab held down) don't keep every page passed on the way drawn.
            let from = settledPage ?? state.currentPage
            let drawn = (min(from, state.currentPage) - 1)...(max(from, state.currentPage) + 1)
            #if !APP_STORE
            let _ = DebugScript.drawnPages = drawn
            #endif
            HStack(spacing: 0) {
                ForEach(0..<count, id: \.self) { p in
                    Group {
                        if drawn.contains(p) {
                            PageView(page: p, size: geo.size)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(width: w, height: geo.size.height)
                    // Neighbours peek into the side margins; only the page shown takes clicks
                    // and VoiceOver. (Drags find their targets on the current page by arithmetic.)
                    .allowsHitTesting(p == state.currentPage)
                    .accessibilityHidden(p != state.currentPage)
                }
            }
            .offset(x: -CGFloat(state.currentPage) * w + state.swipeOffset)
            .frame(width: w, alignment: .leading)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("root")) } action: {
                state.drag.pagerFrame = $0
                if state.drag.pagerSize != $0.size { state.drag.pagerSize = $0.size }
            }
        }
        .clippedSideways()
        // Pages run left to right in every language, as the swipes and arrow keys do.
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: state.currentPage) { old, _ in settledPage = old }
        .task(id: state.currentPage) {
            // Longer than the page spring takes to come to rest.
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            settledPage = nil
        }
    }
}

struct PageView: View {
    @Environment(AppState.self) var state
    let page: Int
    let size: CGSize

    /// Display entries: items, plus a placeholder for the drop gap on the current page.
    var entries: [(id: UUID, item: GridItem?)] {
        var list: [(id: UUID, item: GridItem?)] = state.remainingItems(page: page).map { ($0.id, $0) }
        if state.drag.active, page == state.currentPage, state.openFolder == nil,
           let gap = state.drag.gap {
            list.insert((Self.gapID, nil), at: min(gap, list.count))
        }
        return list
    }

    static let gapID = UUID()

    @Environment(\.reduceMotion) var reduceMotion

    /// A sort's move for the tile at `index`: a little after the one before it.
    func waveAnimation(_ index: Int) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.74).delay(Double(index) * 0.016)
    }

    /// For the last page, when at least two of its rows are empty: what was opened last that
    /// isn't on it, a row's worth at most. Not while arranging, nor while dragging.
    func shelfItems(count: Int) -> [GridItem] {
        let rows = state.grid.rows, columns = state.grid.columns
        guard page == state.grid.pages.count - 1, rows >= 3, count <= (rows - 2) * columns,
              !state.editing, !state.drag.active, !state.recents.isEmpty else { return [] }
        let here = Set(state.grid.pages[page].items.flatMap { item in item.folder.map { $0.items.map(\.id) } ?? [item.id] })
        return Array(state.recents.filter { !here.contains($0.id) }.prefix(min(columns, 7)))
    }

    @AccessibilityFocusState var voiceOverFocus: UUID?

    var body: some View {
        let layout = GridLayout(size: size, rows: state.grid.rows, columns: state.grid.columns, maxCellAspect: GridLayout.pageCellAspect)
        let icon = layout.iconSize(scale: state.prefs.iconScale, labels: state.prefs.showLabels)
        // Read here once, not in every cell: a cell's body then reruns only when its own
        // focus, selection or merge highlight changes, not on every arrow key.
        let entries = entries
        // By ID: `focusIndex` counts the page's items, but during a drag the cells leave out the
        // dragged ones and hold a gap, so their positions no longer match it.
        let focus = page == state.currentPage && state.openFolder == nil
            ? state.focusIndex.flatMap { state.grid.pages[safe: page]?.items[safe: $0]?.id } : nil
        let selection = state.selection
        let mergeTarget = state.drag.mergeTarget
        let editing = state.editing
        let current = page == state.currentPage
        let hovers = current && !state.drag.active && state.openFolderID == nil && state.textEdit == nil
        // Kept empty: the open folder's tile (the panel grew out of it), and tiles a dropped icon
        // is still gliding into.
        let hidden = (state.landing?.hides ?? []).union(state.openFolderID.map { [$0] } ?? [])
        let columns = state.grid.columns, rows = state.grid.rows
        let peek = state.peekFolderID
        let wave = state.sortWave
        // Where the grid was called from (the pointer, a hot corner, the menu-bar icon), in
        // this page's space: the tiles come out of there. Nil: from the middle.
        let origin = current ? state.showOrigin.map { CGPoint(x: $0.x - state.drag.pagerFrame.minX, y: $0.y - state.drag.pagerFrame.minY) } : nil
        let cellDiagonal = max(hypot(layout.cell.width, layout.cell.height), 1)
        let focusIndex = focus.flatMap { id in entries.firstIndex { $0.id == id } }
        ZStack(alignment: .topLeading) {
            if let focusIndex, let item = entries[focusIndex].item, !selection.contains(item.id) {
                FocusHalo(center: layout.center(focusIndex),
                          size: FocusHalo.size(iconSize: icon, labels: state.prefs.showLabels && layout.labelsFit(iconSize: icon), cell: layout.cell),
                          tint: item.hoverTint)
            }
            ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                if let item = entry.item {
                    let center = layout.center(index)
                    let dx = Double(index % columns) - Double(columns - 1) / 2
                    let dy = Double(index / columns) - Double(rows - 1) / 2
                    let toOrigin = origin.map { CGSize(width: $0.x - center.x, height: $0.y - center.y) }
                    ItemCell(item: item, iconSize: icon, selected: selection.contains(item.id), focused: focus == item.id,
                             mergeTarget: mergeTarget == item.id, editing: editing, hovers: hovers,
                             peekBelow: index < columns,
                             peekEdge: index % columns == 0 ? .leading : index % columns == columns - 1 ? .trailing : .center)
                        .modifier(AppearMotion(distance: toOrigin.map { hypot($0.width, $0.height) / cellDiagonal } ?? hypot(dx, dy),
                                               order: index, current: current, toOrigin: toOrigin))
                        // A folder's peek reaches over the tiles beside it.
                        .zIndex(peek == item.id ? 1 : 0)
                        .opacity(hidden.contains(item.id) ? 0 : 1)
                        .accessibilityFocused($voiceOverFocus, equals: item.id)
                        .frame(width: layout.cell.width, height: layout.cell.height)
                        // In and out of the search results: only the page shown, and not
                        // while dragging, which moves tiles itself.
                        .tileMatch(item.id, active: current && !state.drag.active)
                        .position(center)
                        // A sort: each tile a moment after the one before it, in its new order.
                        .animation(waveAnimation(index), value: wave)
                        // Removed, a tile shrinks away as the rest close up.
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .overlay {
            // The last page's spare rows: what was opened last, rather than a bare stretch.
            let shelf = shelfItems(count: entries.count)
            if !shelf.isEmpty {
                let usedRows = CGFloat((entries.count + columns - 1) / columns)
                let top = usedRows * layout.cell.height
                RecentShelf(items: shelf, iconSize: max(28, icon * 0.6))
                    .frame(maxWidth: layout.cell.width * CGFloat(columns))
                    .position(x: size.width / 2, y: (top + size.height) / 2)
                    .transition(.opacity.combined(with: .offset(y: 10)))
            }
        }
        .animation(.easeOut(duration: 0.25), value: editing || state.drag.active)
        .environment(\.gridLabelsFit, layout.labelsFit(iconSize: icon))
        .environment(\.gridJiggles, page == state.currentPage)
        // VoiceOver follows the keyboard focus, also onto a page drawn afresh with focus on it
        // (⌘4, End, a page dot further away, a search result revealed).
        .onChange(of: focus, initial: true) { _, id in
            if let id { voiceOverFocus = id }
        }
        // And the keyboard focus follows VoiceOver, so ⌫, Return or Space act on the item it
        // reads out, not on one the focus ring was left on.
        .onChange(of: voiceOverFocus) { _, id in
            guard let id, page == state.currentPage, state.openFolder == nil, !state.drag.active,
                  let i = entries.firstIndex(where: { $0.id == id }), i != state.focusIndex else { return }
            state.focusIndex = i
        }
    }
}

/// An item on a page, with its interactions.
struct ItemCell: View {
    @Environment(AppState.self) var state
    let item: GridItem
    let iconSize: CGFloat
    let selected: Bool
    let focused: Bool
    let mergeTarget: Bool
    let editing: Bool
    /// Whether it reacts to the pointer over it: not during a drag or behind a folder.
    var hovers = true
    /// On the top row, a folder's peek opens below it rather than above, off the page.
    var peekBelow = false
    /// On the first or last column, the peek lines up with that side, as the page clips past it.
    var peekEdge: HorizontalAlignment = .center
    /// Set while a long press that entered edit mode is held: its release is not a tap.
    @State var swallowTap = false
    /// The wait before a folder under the pointer shows what's in it.
    @State var peekWait: Task<Void, Never>?

    var body: some View {
        ItemView(
            item: item,
            iconSize: iconSize,
            selected: selected,
            focused: focused,
            mergeTarget: mergeTarget,
            editing: editing,
            onDelete: { state.remove([item.id]) }
        )
        .modifier(TileMotion(enabled: hovers, cornerRadius: 14, tint: item.hoverTint))
        .modifier(OpenMotion(id: item.id))
        .modifier(FileDragLook(item: item))
        .overlay(alignment: peekBelow ? .bottom : .top) {
            // A line along the tile's top (or bottom) edge, which the peek stands on (or hangs from).
            Color.clear
                .frame(height: 0)
                .overlay(alignment: Alignment(horizontal: peekEdge, vertical: peekBelow ? .top : .bottom)) {
                    if let folder = item.folder, state.peekFolderID == item.id {
                        FolderPeek(folder: folder)
                            .padding(peekBelow ? .top : .bottom, 4)
                            .transition(.scale(scale: 0.8, anchor: peekBelow ? .top : .bottom).combined(with: .opacity))
                    }
                }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: state.peekFolderID == item.id)
        .onHover { inside in
            guard item.folder != nil else { return }
            peekWait?.cancel()
            if inside && hovers && !editing {
                peekWait = Task {
                    try? await Task.sleep(for: .milliseconds(550))
                    guard !Task.isCancelled, state.isShown, state.openFolderID == nil, !state.drag.active else { return }
                    state.peekFolderID = item.id
                }
            } else if state.peekFolderID == item.id {
                state.peekFolderID = nil
            }
        }
        .onChange(of: hovers || editing) {
            // A drag, a folder opening or edit mode put it away.
            guard !hovers || editing else { return }
            peekWait?.cancel()
            if state.peekFolderID == item.id { state.peekFolderID = nil }
        }
        .onTapGesture { tapped() }
        .modifier(ItemAccessibilityActions(id: item.id, selected: selected, isFolder: item.folder != nil, open: { state.activate(item) }))
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.7).onEnded { _ in
                guard !state.drag.active, !state.editing else { return }
                swallowTap = true
                withAnimation(AppState.dragMotion(.default)) { state.editing = true }
                Task {
                    while NSEvent.pressedMouseButtons & 1 != 0 { try? await Task.sleep(for: .milliseconds(50)) }
                    // Leave time for the release's tap to arrive and be swallowed.
                    try? await Task.sleep(for: .milliseconds(150))
                    swallowTap = false
                }
            }
        )
        .contextMenu { ItemMenu(item: item) }
    }

    func tapped() {
        if swallowTap {
            swallowTap = false
            return
        }
        let mods = NSEvent.modifierFlags
        if mods.contains(.command) {
            state.toggleSelection(item.id)
        } else if mods.contains(.shift) {
            state.extendSelection(to: item.id)
        } else if state.editing {
            // Edit mode never launches: a click selects, or opens a folder to arrange it.
            // With a selection out of view only (on other pages), a click opens it too.
            let selectionShown = state.selection.count > state.selectionOutOfView
            if item.folder != nil && !selectionShown { state.activate(item) } else { state.toggleSelection(item.id) }
        } else {
            state.activate(item, allApps: mods.contains(.option))
        }
    }
}
