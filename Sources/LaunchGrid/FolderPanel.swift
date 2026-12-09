import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Folder

struct FolderPanel: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast
    let folder: Folder

    var body: some View {
        GeometryReader { geo in
            let grid = state.grid
            let pager = state.drag.pagerSize
            let cols = FolderLayout.columns(apps: folder.items.count, grid: grid)
            let rows = FolderLayout.rows(apps: folder.items.count, grid: grid)
            let pages = FolderLayout.pageCount(apps: folder.items.count, grid: grid)
            // The page's cells, but never more than the overlay has room for once the panel's
            // padding, name and dots are around them (a small window with many rows).
            let room = CGSize(width: geo.size.width - 64, height: geo.size.height - (pages > 1 ? 150 : 125))
            // As wide as the page's cells, which stop widening past `GridLayout.pageCellAspect`.
            let pageWidth = pager.width > 0 ? state.pageLayout.cell.width * CGFloat(grid.columns) : 0
            let cellH = min(max(pager.height, 300) / CGFloat(grid.rows), max(room.height, 0) / CGFloat(rows))
            // No wider than tall: a wide display's page cells would spread a few apps far apart.
            let cellW = min(min(max(pageWidth, 400), room.width) / CGFloat(grid.columns), cellH * Self.cellAspect)
            let gridSize = CGSize(width: max(cellW, 0) * CGFloat(cols), height: max(cellH, 0) * CGFloat(rows))
            VStack(spacing: 10) {
                Text(folder.name)
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: max(gridSize.width, 240))
                    .onTapGesture { state.beginRename(folder.id) }
                    .help("Click to rename")
                    .accessibilityAddTraits(.isButton)
                    // VoiceOver lands here when the folder opens (the panel is modal): with the
                    // count, it says how much is in it. An announcement at low priority went
                    // unspoken, and a value is read before the name.
                    .accessibilityLabel(Text(verbatim: "\(folder.name), ") + folder.sizeText)
                    .accessibilityHint("Renames the folder")
                    .accessibilityAction { state.beginRename(folder.id) }
                ZStack(alignment: .topLeading) {
                    FolderPageContent(folder: folder, size: gridSize)
                        .offset(x: state.folderSwipeOffset)
                }
                .frame(width: gridSize.width, height: gridSize.height)
                .clippedSideways()
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                    state.drag.folderGridFrame = $0
                }
                // During a drag, the pages its items leave fewer of.
                let dots = state.shownFolderPageCount
                if pages > 1 {
                    HStack(spacing: 10) {
                        ForEach(0..<dots, id: \.self) { p in
                            // Hit target as large as the page dots'.
                            Circle()
                                .fill(.white.opacity(p == state.folderPage ? 0.95 : contrast == .increased ? 0.6 : 0.35))
                                .frame(width: 7, height: 7)
                                .padding(4)
                                .contentShape(Circle().inset(by: -4))
                                .onTapGesture { state.flipPage(p - state.folderPage) }
                                .accessibilityLabel("Folder page \(p + 1) of \(dots)")
                                .accessibilityAddTraits(p == state.folderPage ? [.isButton, .isSelected] : .isButton)
                                .accessibilityAction { state.flipPage(p - state.folderPage) }
                        }
                    }
                }
            }
            .padding(24)
            // Darker under the glass than the smaller surfaces: the grid behind a panel this
            // size would otherwise show through busily around the folder's own icons.
            .background(.black.opacity(contrast == .increased ? 0.55 : 0.32), in: RoundedRectangle(cornerRadius: 32, style: .continuous))
            // A wash of its own apps' colours, left to right as they stand, so each folder has
            // a look of its own; none with Increase Contrast or when no icon has a colour yet.
            .background {
                if contrast != .increased, let wash = Self.wash(folder) {
                    RoundedRectangle(cornerRadius: 32, style: .continuous).fill(wash).opacity(0.22)
                }
            }
            .glassSurface(RoundedRectangle(cornerRadius: 32, style: .continuous))
            .shadow(color: .black.opacity(0.25), radius: 30, y: 12)
            .contentShape(RoundedRectangle(cornerRadius: 32))
            .onTapGesture {}
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                state.drag.folderPanelFrame = $0
            }
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
            // Measured in the panel's own space, which fills the overlay as the root does: in the
            // root's, frames come out scaled while the panel's transition runs, and the last one
            // (the panel at rest) wasn't always reported, leaving drags aimed at a stale frame.
            .coordinateSpace(name: Self.space)
        }
    }

    nonisolated static let space = "folderPanel"
    /// The widest a folder's cell is for its height.
    static let cellAspect: CGFloat = 1.05

    /// The colours of the folder's first apps that have one, as a gradient across the panel.
    static func wash(_ folder: Folder) -> LinearGradient? {
        let tints = folder.items.prefix(9).compactMap(\.gridItem.hoverTint)
        guard !tints.isEmpty else { return nil }
        let stops = tints.count == 1 ? [tints[0], tints[0]] : Array(tints.prefix(4))
        return LinearGradient(colors: stops, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct FolderPageContent: View {
    @Environment(AppState.self) var state
    @AccessibilityFocusState var voiceOverFocus: UUID?
    let folder: Folder
    let size: CGSize

    var body: some View {
        let layout = GridLayout(size: size, rows: FolderLayout.rows(apps: folder.items.count, grid: state.grid),
                                columns: FolderLayout.columns(apps: folder.items.count, grid: state.grid))
        let icon = state.folderIconSize(layout)
        let perPage = FolderLayout.perPage(state.grid)
        var entries: [(id: UUID, member: FolderMember?)] = state.remainingFolderItems().map { ($0.id, $0) }
        if state.drag.active, case .folder(let fid) = state.drag.source, fid == folder.id, let gap = state.drag.gap {
            entries.insert((PageView.gapID, nil), at: min(gap, entries.count))
        }
        let start = state.folderPage * perPage
        let visible = Array(entries.enumerated()).filter { $0.offset >= start && $0.offset < start + perPage }
        // By ID, as on a page: a drag leaves out the dragged members and adds a gap.
        let focus = state.focusIndex.flatMap { folder.items[safe: $0]?.id }
        let selection = state.selection
        let editing = state.editing
        let hovers = !state.drag.active && state.textEdit == nil
        let hidden = state.landing?.hides ?? []
        let focusOffset = focus.flatMap { id in visible.first { $0.element.id == id }?.offset }
        return ZStack(alignment: .topLeading) {
            if let focusOffset, let member = entries[focusOffset].member, !selection.contains(member.id) {
                FocusHalo(center: layout.center(focusOffset - start),
                          size: FocusHalo.size(iconSize: icon, labels: state.prefs.showLabels && layout.labelsFit(iconSize: icon), cell: layout.cell),
                          tint: member.gridItem.hoverTint)
            }
            ForEach(visible, id: \.element.id) { offset, entry in
                if let member = entry.member {
                    FolderItemCell(member: member, iconSize: icon, selected: selection.contains(member.id), focused: focus == member.id,
                                   editing: editing, hovers: hovers)
                        .opacity(hidden.contains(member.id) ? 0 : 1)
                        .accessibilityFocused($voiceOverFocus, equals: member.id)
                        .frame(width: layout.cell.width, height: layout.cell.height)
                        .position(layout.center(offset - start))
                        .transition(.scale(scale: 0.3).combined(with: .opacity))
                }
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.gridLabelsFit, layout.labelsFit(iconSize: icon))
        // VoiceOver follows the keyboard focus, also into a folder opened with focus in it.
        .onChange(of: focus, initial: true) { _, id in
            if let id { voiceOverFocus = id }
        }
        .onChange(of: voiceOverFocus) { _, id in
            guard let id, state.openFolderID == folder.id, !state.drag.active,
                  let i = entries.firstIndex(where: { $0.id == id }), i != state.focusIndex else { return }
            state.focusIndex = i
        }
    }
}

/// An app or action in the open folder, with its interactions.
struct FolderItemCell: View {
    @Environment(AppState.self) var state
    let member: FolderMember
    let iconSize: CGFloat
    let selected: Bool
    let focused: Bool
    let editing: Bool
    var hovers = true
    /// Set while a long press that entered edit mode is held: its release is not a tap.
    @State var swallowTap = false

    var body: some View {
        let item = member.gridItem
        ItemView(item: item, iconSize: iconSize, selected: selected, focused: focused,
                 editing: editing, onDelete: { state.remove([member.id]) })
            .modifier(TileMotion(enabled: hovers, cornerRadius: 14, tint: item.hoverTint))
            .modifier(OpenMotion(id: member.id))
            .modifier(FileDragLook(item: item))
            .onTapGesture {
                if swallowTap { swallowTap = false; return }
                let mods = NSEvent.modifierFlags
                if mods.contains(.command) { state.toggleSelection(member.id) }
                else if mods.contains(.shift) { state.extendSelection(to: member.id) }
                // Edit mode never launches: a click selects.
                else if state.editing { state.toggleSelection(member.id) }
                // Launches the app, or runs the action, as on a page.
                else { state.activate(item) }
            }
            .modifier(ItemAccessibilityActions(id: member.id, selected: selected, open: { state.activate(item) }))
            .simultaneousGesture(
                // As on a page: a long press enters edit mode.
                LongPressGesture(minimumDuration: 0.7).onEnded { _ in
                    guard !state.drag.active, !state.editing else { return }
                    swallowTap = true
                    withAnimation(AppState.dragMotion(.default)) { state.editing = true }
                    Task {
                        while NSEvent.pressedMouseButtons & 1 != 0 { try? await Task.sleep(for: .milliseconds(50)) }
                        try? await Task.sleep(for: .milliseconds(150))
                        swallowTap = false
                    }
                }
            )
            .contextMenu { ItemMenu(item: item) }
    }
}

extension Folder {
    /// How much it holds, as VoiceOver reads it: "3 apps", or "3 items" once it holds actions.
    var sizeText: Text {
        actions.isEmpty ? Text("\(items.count) apps") : Text("\(items.count) items")
    }
}

/// VoiceOver actions for a grid or folder item. The default action does what a click does:
/// in edit mode it selects (a folder opens when nothing is selected), otherwise it opens.
/// The ✕ button, merged into the item, can't be reached, so removing (and renaming and
/// selecting) are named actions.
/// Reads the state only in its actions, which run later: what the body shows comes in as
/// properties, so a selection change redraws only the cells it changes.
struct ItemAccessibilityActions: ViewModifier {
    @Environment(AppState.self) var state
    let id: UUID
    let selected: Bool
    var isFolder = false
    let open: () -> Void

    func body(content: Content) -> some View {
        content
            .accessibilityAction {
                if !state.editing || (isFolder && state.selection.isEmpty) { open() } else { state.toggleSelection(id) }
            }
            .accessibilityAction(named: selected ? Text("Deselect") : Text("Select")) { state.toggleSelection(id) }
            .accessibilityAction(named: "Rename") { state.beginRename(id) }
            .accessibilityAction(named: "Remove") { state.remove([id]) }
    }
}

// MARK: - Inline text editing

struct TextEditCard: View {
    @Environment(AppState.self) var state
    let request: TextEditRequest
    @State var text = ""
    @FocusState var focused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.3).ignoresSafeArea()
                .onTapGesture { state.textEdit = nil }
            VStack(alignment: .leading, spacing: 12) {
                Text(request.title).font(.headline)
                TextField(request.isPageTitle ? "Page Title" : "Name", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { state.commitTextEdit(text) }
                HStack {
                    Spacer()
                    Button("Cancel") { state.textEdit = nil }
                        .keyboardShortcut(.cancelAction)
                    Button("Save") { state.commitTextEdit(text) }
                        .keyboardShortcut(.defaultAction)
                }
            }
            .frame(width: 280)
            .padding(20)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .shadow(radius: 20)
        }
        .onAppear {
            text = request.text
            focused = true
        }
    }
}
