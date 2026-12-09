import AppKit
import SwiftUI
import LaunchGridCore

/// Root of the overlay: background, search, pager, page dots, folder and drag layers.
struct GridRootView: View {
    @Environment(AppState.self) var state
    @Environment(\.reduceMotion) var reduceMotion
    @Environment(\.accessibilityReduceTransparency) var reduceTransparency
    @State var size: CGSize = .zero
    /// Ties each tile on the page to its search result, so typing lifts the matches out of
    /// the grid into the results, and clearing the search puts them back.
    @Namespace var tiles

    var body: some View {
        // A folder or the rename card is modal: VoiceOver stays out of what's beneath it.
        let folderModal = state.openFolder != nil
        let editModal = state.textEdit != nil || state.panelUp
        let tint = state.prefs.tintFromBackground ? state.backgroundTint.map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue) } : nil
        ZStack {
            BackgroundView()
                .contentShape(Rectangle())
                .onTapGesture { backgroundClicked() }
                .contextMenu { BackgroundMenu() }
                .accessibilityHidden(folderModal || editModal)

            VStack(spacing: 0) {
                TopBar()
                    .padding(.top, 22)
                    .padding(.bottom, 10)
                // Always this tall, empty or not: a title, the suggestions row or a page's number
                // coming and going (only some pages have one) never resizes the grid under it.
                ZStack {
                    Color.clear
                    if state.query.isEmpty { PageTitle() } else { SearchHintLine() }
                }
                .frame(height: 36)
                Group {
                    if state.query.isEmpty {
                        Pager()
                            .transition(.opacity)
                    } else {
                        SearchResultsView()
                            .transition(.opacity)
                    }
                }
                // Starting or ending a search: the matching tiles fly between their places on
                // the page and in the results (`tileMatch`), the rest fade.
                .animation(reduceMotion || !state.isShown ? nil : .spring(response: 0.38, dampingFraction: 0.84), value: state.query.isEmpty)
                .environment(\.tileNamespace, reduceMotion ? nil : tiles)
                PageDots()
                    .frame(height: 44)
                    .padding(.bottom, 18)
            }
            .padding(.horizontal, 48)
            .scaleEffect(state.pinchScale)
            // An open folder sets the grid back out of focus, so its own icons stand clear of
            // the ones behind its glass. Reduce Transparency already makes the glass opaque.
            .blur(radius: folderModal && !reduceTransparency ? 14 : 0)
            .animation(state.isShown ? .easeOut(duration: 0.25) : nil, value: folderModal)
            .disabled(state.showingSpringCleaning)
            .accessibilityHidden(folderModal || editModal)

            ZStack {
                if let folder = state.openFolder {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { state.closeFolder() }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    FolderPanel(folder: folder)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityHidden(editModal)
                        .transition(reduceMotion ? .opacity : folderTransition(folder))
                }
            }
            // Opening and closing animate from here, not through `withAnimation`: called right
            // after another change (grouping makes the folder, then opens it), `withAnimation`
            // brought the view up to date first and the opening then sometimes never showed,
            // leaving a folder open that nobody could see.
            // With Reduce Motion, a short fade, as for the rename card.
            .animation(state.isShown ? AppState.pageAnimation ?? .easeOut(duration: 0.15) : nil, value: state.openFolderID)
            // The Dock's badges, read while the grid is up (Settings › Appearance).
            .task(id: "\(state.isShown) \(state.prefs.showDockBadges)") { await state.followDockBadges() }

            DragLayer()
            LandingLayer()

            ZStack {
                if let edit = state.textEdit {
                    TextEditCard(request: edit)
                        // A new request (another rename) starts over with its own text.
                        .id(edit.id)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                }
            }
            // `textEdit` changes outside any animation. With Reduce Motion, a short fade.
            .animation(state.isShown ? AppState.pageAnimation ?? .easeOut(duration: 0.15) : nil, value: state.textEdit?.id)

            // Only its Undo button takes clicks; the rest goes to the grid beneath.
            ToastLayer()
                .disabled(state.showingSpringCleaning)
                .allowsHitTesting(state.toastUndoable)

            TourLayer()
                .accessibilityHidden(folderModal || editModal)

            VStack {
                Spacer()
                if state.commandHeld {
                    ShortcutStrip()
                        .padding(.bottom, 72)
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
            }
            .animation(.easeOut(duration: 0.18), value: state.commandHeld)
            .allowsHitTesting(false)

            ZStack {
                if state.showingShortcuts {
                    Color.black.opacity(0.5)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { state.showingShortcuts = false }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    ShortcutsPanel()
                        .accessibilityAddTraits(.isModal)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .animation(state.isShown ? AppState.pageAnimation ?? .easeOut(duration: 0.15) : nil, value: state.showingShortcuts)

            ZStack {
                if state.showingSpringCleaning {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { state.showingSpringCleaning = false }
                        .transition(.opacity)
                        .accessibilityHidden(true)
                    SpringCleaningPanel()
                        .accessibilityAddTraits(.isModal)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .animation(state.isShown ? AppState.pageAnimation ?? .easeOut(duration: 0.15) : nil, value: state.showingSpringCleaning)
        }
        // Hiding for a flight, everything but the flying icon fades, so it's seen all the way
        // into its window over the desktop rather than fading out with the grid.
        .opacity(state.flightFading ? 0 : 1)
        .animation(state.flightFading ? .easeIn(duration: LaunchFlight.duration * 0.7) : nil, value: state.flightFading)
        .overlay { LaunchFlightLayer() }
        .coordinateSpace(name: "root")
        .onGeometryChange(for: CGPoint.self) { $0.frame(in: .global).origin } action: {
            state.drag.rootOrigin = $0
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 6, coordinateSpace: .named("root"))
                .onChanged { state.dragChanged(start: $0.startLocation, location: $0.location) }
                .onEnded { state.dragEnded(start: $0.startLocation, location: $0.location, predicted: $0.predictedEndLocation) }
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: {
            size = $0
            state.drag.rootSize = $0
        }
        // The tiles themselves settle in and drift out (`AppearMotion`); the whole fades. Hiding to
        // open an item, the window's own fade does it, so the opened tile's zoom stays in view.
        .opacity(state.isShown || state.launchingID != nil ? 1 : 0)
        .animation(.easeOut(duration: 0.15), value: state.isShown)
        .environment(\.colorScheme, .dark)
        .environment(\.backgroundTint, tint)
    }

    /// The open folder grows out of its tile and shrinks back into it: from the tile's place and
    /// size to the middle. Where the tile isn't on the page shown, it grows from the middle.
    func folderTransition(_ folder: Folder) -> AnyTransition {
        let frame = state.drag.pagerFrame
        guard size != .zero, frame != .zero,
              let i = state.currentItems.firstIndex(where: { $0.id == folder.id }) else {
            return .scale(scale: 0.85).combined(with: .opacity)
        }
        let c = state.iconCenter(i, inFolder: false)
        let tile = CGPoint(x: frame.minX + c.x, y: frame.minY + c.y)
        // The panel this folder opens to: its shown columns of page-sized cells and the panel's
        // padding (the last panel's measured width belongs to another folder, maybe narrower).
        let cols = FolderLayout.columns(apps: folder.items.count, grid: state.grid)
        let cell = state.pageLayout.cell
        let cellW = min(cell.width, cell.height * FolderPanel.cellAspect)
        let panel = cellW > 0 ? cellW * CGFloat(cols) + 48 : size.width * 0.6
        let offset = CGSize(width: tile.x - size.width / 2, height: tile.y - size.height / 2)
        return .folderZoom(offset: offset, startScale: min(0.5, state.pageIconSize / max(panel, 1)))
    }

    /// Steps back one level, in Esc's order: search, edit mode, then the selection.
    func backgroundClicked() {
        if state.textEdit != nil { return }
        if !state.query.isEmpty {
            state.endSearch()
        } else if state.editing {
            state.editing = false
        } else if !state.selection.isEmpty {
            state.selection.removeAll()
        } else if state.prefs.hideOnEmptyClick {
            state.onHide()
        }
    }
}

/// The toast, animated on its own so grid changes made alongside it don't animate too.
/// It fades in place with Reduce Motion.
struct ToastLayer: View {
    @Environment(AppState.self) var state
    @Environment(\.reduceMotion) var reduceMotion

    /// "Removed Safari — ⌘Z to undo" as "Removed Safari", beside its Undo button.
    static func withoutUndoHint(_ text: String) -> String {
        let hint = String(localized: "— ⌘Z to undo")
        guard let r = text.range(of: hint, options: .backwards) else { return text }
        return text[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        VStack {
            Spacer()
            if let toast = state.toast {
                HStack(spacing: 12) {
                    if state.toastSparkles {
                        Image(systemName: "sparkles")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(LinearGradient(colors: [.yellow, .orange, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .symbolEffect(.bounce, options: .repeat(2), value: state.celebrationCount)
                            .accessibilityHidden(true)
                    }
                    Text(state.toastUndoable ? Self.withoutUndoHint(toast) : toast)
                        .font(.callout.weight(.medium))
                    if state.toastUndoable {
                        Button {
                            state.undo()
                            state.toast = nil
                            state.toastUndoable = false
                        } label: {
                            HStack(spacing: 4) {
                                Text("Undo")
                                Text(verbatim: "⌘Z").foregroundStyle(.secondary)
                            }
                            .font(.callout.weight(.semibold))
                            .padding(.horizontal, 10).padding(.vertical, 4)
                            .background(.white.opacity(0.16), in: Capsule())
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Undo")
                    }
                }
                .padding(.leading, state.toastSparkles ? 12 : 16).padding(.trailing, state.toastUndoable ? 6 : 16).padding(.vertical, state.toastUndoable ? 5 : 9)
                .glassSurface(Capsule())
                .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
                .padding(.bottom, 80)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(response: 0.34, dampingFraction: 0.78), value: state.toast)
        // VoiceOver doesn't see a toast appear; "Removed — ⌘Z to undo" is worth hearing.
        .onChange(of: state.toast) { _, toast in
            if let toast { AccessibilityNotification.Announcement(toast).post() }
        }
        // Nor the grid opening: the app isn't made active, so nothing else tells it.
        .onChange(of: state.showCount) {
            guard let page = pageDescription else { return }
            AccessibilityNotification.Announcement(String(localized: "LaunchGrid, \(page)")).post()
        }
        // Nor a page flip with nothing focused (Tab, a swipe), nor edit mode turning on or off.
        // With an item focused, VoiceOver moves to it, which says enough; during a drag, edge
        // flips would announce every page passed.
        .onChange(of: state.currentPage) {
            guard state.isShown, state.focusIndex == nil, !state.drag.active, let page = pageDescription else { return }
            AccessibilityNotification.Announcement(page).post()
        }
        .onChange(of: state.editing) { _, editing in
            guard state.isShown else { return }
            AccessibilityNotification.Announcement(editing ? String(localized: "Editing layout") : String(localized: "Done editing")).post()
        }
    }

    /// "Page 2 of 3", with its title if it has one.
    var pageDescription: String? {
        let page = state.currentPage
        guard state.grid.pages.indices.contains(page) else { return nil }
        let count = state.grid.pages.count
        return state.grid.pages[page].title.map { String(localized: "Page \(page + 1) of \(count), \($0)") }
            ?? String(localized: "Page \(page + 1) of \(count)")
    }
}
