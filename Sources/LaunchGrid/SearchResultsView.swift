import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Search results

struct SearchResultsView: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.reduceMotion) var reduceMotion
    @AccessibilityFocusState var voiceOverFocus: UUID?

    /// The line under a result's name: the top hit says what it is, where it is and when it was
    /// last opened, when its row has room for the line (`SearchLayout.heroFitsCaption`); a
    /// System Settings pane or a LaunchGrid command says so.
    func caption(_ match: Search.Match, hero: Bool, fits: Bool) -> String? {
        if hero { return fits ? state.searchContext(match.item) : nil }
        if match.item.action.flatMap({ SettingsPane.pane(for: $0.id) }) != nil { return String(localized: "System Settings") }
        if match.item.action.flatMap({ AppCommand.command(for: $0.id) }) != nil { return "LaunchGrid" }
        return nil
    }

    var body: some View {
        GeometryReader { geo in
            let layout = GridLayout(size: geo.size, rows: state.grid.rows, columns: state.grid.columns, maxCellAspect: GridLayout.pageCellAspect)
            let icon = layout.iconSize(scale: state.prefs.iconScale, labels: state.prefs.showLabels)
            let results = state.searchResults
            let labels = state.prefs.showLabels && layout.labelsFit(iconSize: icon)
            let places = SearchLayout(grid: layout, count: results.count, hero: state.searchPage == 0,
                                      minRowHeight: SearchLayout.minRowHeight(iconSize: icon, labels: labels),
                                      captionRoom: labels ? SearchLayout.captionHeight(iconSize: icon) : 0)
            let heroIcon = places.heroIconSize(iconSize: icon, labels: labels)
            // The others on the top hit's row line their icons up with its.
            let lift = places.topRowLift(heroIconSize: heroIcon, heroCaption: labels && results.first.map {
                $0.argument ?? caption($0, hero: true, fits: places.heroFitsCaption) } != nil)
            ZStack(alignment: .topLeading) {
                // An answer is what was asked for: no "No Results" under it.
                if results.isEmpty && state.searchAnswer == nil {
                    NoResultsView()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .transition(.opacity)
                }
                if let i = state.focusIndex, let match = results[safe: i] {
                    let isHero = places.hero && i == 0
                    let top = places.inTopRow(i)
                    FocusHalo(center: places.center(i).offset(y: top && !isHero ? -lift : 0),
                              size: FocusHalo.size(iconSize: top ? heroIcon : icon, labels: labels,
                                                   cell: CGSize(width: top ? places.topRowWidth(heroIconSize: heroIcon) : layout.cell.width,
                                                                height: top ? places.heroRowHeight : places.rowHeight),
                                                   caption: match.argument ?? caption(match, hero: isHero, fits: places.heroFitsCaption)),
                              tint: match.item.hoverTint)
                }
                ForEach(Array(results.enumerated()), id: \.element.id) { i, match in
                    let isHero = places.hero && i == 0
                    // With a few results, they all stand on the top hit's row, as large as it.
                    let top = places.inTopRow(i)
                    let caption = caption(match, hero: isHero, fits: places.heroFitsCaption)
                    ItemView(item: match.item, iconSize: top ? heroIcon : icon, focused: state.focusIndex == i, argument: match.argument,
                             query: match.argument == nil ? state.query : nil,
                             caption: caption, captionWidth: top ? places.topRowWidth(heroIconSize: heroIcon) - 12 : nil)
                        .overlay(alignment: .topLeading) {
                            // ⌘ held: ⌘ and this number opens it.
                            if state.commandHeld && i < 9 { KeyBadge(text: "⌘\(i + 1)").offset(x: 4, y: 2) }
                        }
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: state.commandHeld)
                        .modifier(TileMotion(enabled: true, cornerRadius: 14, tint: match.item.hoverTint))
                        .modifier(OpenMotion(id: match.item.id))
                        .modifier(FileDragLook(item: match.item))
                        .onTapGesture { state.activateResult(match) }
                        .accessibilityAction { state.activateResult(match) }
                        .accessibilityFocused($voiceOverFocus, equals: match.id)
                        .contextMenu { ItemMenu(item: match.item) }
                        .frame(width: top ? places.topRowWidth(heroIconSize: heroIcon) : layout.cell.width,
                               height: top ? places.heroRowHeight : places.rowHeight)
                        .tileMatch(match.item.id, active: true)
                        .position(places.center(i).offset(y: top && !isHero ? -lift : 0))
                        // New matches grow in where they rank, dropped ones shrink away.
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
                // When the results all stand on one row, the room under them shows what the
                // focused app (or the top hit) opened lately, as its Dock menu would.
                if places.hero, !results.isEmpty, results.count <= places.topRowCount,
                   let app = (state.focusIndex.flatMap { results[safe: $0] } ?? results.first)?.item.app {
                    RecentStrip(app: app)
                        .frame(maxWidth: geo.size.width - 40)
                        .position(x: geo.size.width / 2, y: places.center(0).y + places.heroRowHeight / 2 + 36)
                        .transition(.opacity)
                }
            }
            // Each keystroke re-ranks: results slide to their new places rather than jump.
            .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86), value: results.map(\.id))
            .onChange(of: state.focusIndex) { _, i in
                if let i, results.indices.contains(i) { voiceOverFocus = results[i].id }
            }
            .onChange(of: state.searchPage) { _, _ in
                voiceOverFocus = state.focusIndex.flatMap { results.indices.contains($0) ? results[$0].id : nil }
            }
            .onChange(of: voiceOverFocus) { _, id in
                guard let id, let i = results.firstIndex(where: { $0.id == id }), i != state.focusIndex else { return }
                state.focusIndex = i
            }
            .environment(\.gridLabelsFit, layout.labelsFit(iconSize: icon))
        }
        // VoiceOver hears how many apps match once typing pauses, not on every keystroke.
        .task(id: state.query) {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, !state.query.isEmpty else { return }
            let count = state.allSearchResults.count
            let text = switch count {
            case 0: String(localized: "No results")
            case 1: String(localized: "1 result")
            default: String(localized: "\(count) results")
            }
            AccessibilityNotification.Announcement(text).post()
        }
    }
}

/// Nothing matched: what can still be done with what was typed, the actions that take an
/// argument (Return runs the first), or how to make one.
struct NoResultsView: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast

    var body: some View {
        let suggestions = state.noResultSuggestions
        VStack(spacing: 18) {
            Text("No Results")
                .font(.title2.weight(.medium))
                .foregroundStyle(.white.opacity(contrast == .increased ? 0.85 : 0.6))
                .modifier(Legible())
            if suggestions.isEmpty {
                VStack(spacing: 8) {
                    Text("An action with {query} in its link can search the web, or anything else, from here.")
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(contrast == .increased ? 0.85 : 0.6))
                        .modifier(Legible())
                        .frame(maxWidth: 420)
                    Button("New Action…") { state.newAction() }
                        .buttonStyle(PillButtonStyle())
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(Array(suggestions.enumerated()), id: \.element.id) { i, action in
                        Button {
                            state.run(action, argument: state.query.trimmingCharacters(in: .whitespaces))
                        } label: {
                            HStack(spacing: 10) {
                                ActionTile(action: action, size: 26)
                                Text("Search “\(state.query)” with \(action.name)")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 8)
                                if i == 0 {
                                    Image(systemName: "return")
                                        .foregroundStyle(.white.opacity(0.6))
                                        .accessibilityHidden(true)
                                }
                            }
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12).padding(.vertical, 7)
                            .frame(width: 380)
                            .background(.white.opacity(i == 0 ? 0.16 : 0.08), in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .modifier(TileMotion(enabled: true, cornerRadius: 10))
                        .accessibilityHint(i == 0 ? Text("Return runs it") : Text(verbatim: ""))
                    }
                }
            }
        }
    }
}

/// A tile and its search result as one: starting a search, a match on the page shown flies to
/// its place in the results; ending it, it flies back.
struct TileMatch: ViewModifier {
    let id: UUID
    let active: Bool
    @Environment(\.tileNamespace) var namespace

    func body(content: Content) -> some View {
        if let namespace {
            // Inactive, it's matched under an ID nothing else has, which does nothing: dropping
            // the effect would change the view's identity and lose its state mid-drag.
            content.matchedGeometryEffect(id: active ? AnyHashable(id) : AnyHashable(Unmatched(id: id)), in: namespace,
                                          properties: .frame, isSource: true)
        } else {
            content
        }
    }

    struct Unmatched: Hashable { let id: UUID }
}

extension View {
    func tileMatch(_ id: UUID, active: Bool) -> some View {
        modifier(TileMatch(id: id, active: active))
    }

    /// Clipped at the sides only, where the pages beside it would show. Above and below, a
    /// tile's ✕ badge, its hover glow and its lift reach past the frame in a tight grid, and
    /// were cut off flat.
    func clippedSideways() -> some View {
        mask { Rectangle().padding(.vertical, -400) }
    }
}

extension EnvironmentValues {
    /// Ties tiles on the page to their search results (`GridRootView`); nil with Reduce Motion.
    @Entry var tileNamespace: Namespace.ID? = nil
    /// Whether app names fit under the icons of the grid around (`GridLayout.labelsFit`).
    @Entry var gridLabelsFit = true
    /// Off on pages out of view (or only peeking in at the sides): their icons keep still in edit mode.
    @Entry var gridJiggles = true
    /// Reduce Motion, the system's or LaunchGrid's own (`motionSettings()`): views ask this
    /// rather than `accessibilityReduceMotion`.
    @Entry var reduceMotion = false
}

/// Applies the Reduce Motion settings to a window's views. The system's drops sliding and
/// zooming; LaunchGrid's also strips every animation from the views' changes, fades included.
struct MotionSettings: ViewModifier {
    @Environment(AppState.self) var state
    @Environment(\.accessibilityReduceMotion) var system

    func body(content: Content) -> some View {
        let snappy = state.prefs.reduceMotion
        content
            .environment(\.reduceMotion, snappy || system)
            .transaction { t in
                guard snappy else { return }
                t.animation = nil
                t.disablesAnimations = true
            }
    }
}

extension View {
    func motionSettings() -> some View { modifier(MotionSettings()) }
}
