import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Top bar

struct TopBar: View {
    @Environment(AppState.self) var state

    var body: some View {
        TopBarLayout {
            SearchField()
            HStack {
                // A selection made with ⌘-click or ⇧-click outside edit mode gets the same actions.
                // Search results hide the selection: its actions wait until they're cleared.
                // With part of it on other pages, the count says what they act on.
                let count = state.selection.count
                let counted = state.selectionOutOfView > 0
                if state.selectionActionable && count > 1 && state.canGroup(state.orderedSelection) {
                    Button(counted ? "Group \(count)" : "Group") { state.groupSelection() }
                        .buttonStyle(PillButtonStyle())
                }
                if state.selectionActionable {
                    Button(counted ? "Remove \(count)" : "Remove") { state.remove(state.orderedSelection) }
                        .buttonStyle(PillButtonStyle())
                        .help(counted ? String(localized: "Some of the selected items are on other pages") : "")
                }
                if state.editing {
                    Button("Done") { state.editing = false }
                        .buttonStyle(PillButtonStyle(prominent: true))
                }
                // The AppKit menu ⇧⌃Return shows: a SwiftUI menu's key equivalents would answer
                // keys the grid's key handler passes on, such as ⌘Z while renaming.
                Button {
                    state.onShowPageMenu()
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.85))
                        .modifier(Legible())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("More")
                .accessibilityLabel("More")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("root")) } action: {
                    state.drag.menuButtonFrame = $0
                }
            }
            .fixedSize()
        }
    }
}

/// The search field centred and the buttons at the trailing edge. In a narrow window the
/// field moves left of the buttons, then narrows, rather than going under them.
struct TopBarLayout: Layout {
    var gap: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0
        let width = proposal.width ?? subviews.map { $0.sizeThatFits(.unspecified).width }.reduce(gap, +)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let (field, buttons) = (subviews[0], subviews[1])
        let b = buttons.sizeThatFits(.unspecified)
        buttons.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(b))
        let room = bounds.width - b.width - (b.width > 0 ? gap : 0)
        let ideal = field.sizeThatFits(.unspecified).width
        let f = field.sizeThatFits(ProposedViewSize(width: max(0, min(ideal, room)), height: nil))
        // Centred while that clears the buttons, else just left of them, never past the start.
        let x = max(bounds.minX, min(bounds.midX - f.width / 2, bounds.minX + room - f.width))
        field.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(f))
    }
}

struct SearchField: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.backgroundTint) var tint
    @AccessibilityFocusState var voiceOverFocus: Bool

    var body: some View {
        let high = contrast == .increased
        let marked = SearchComposition.shared.marked
        let typing = !(state.query.isEmpty && marked.isEmpty)
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.white.opacity(high ? 0.9 : typing ? 0.8 : 0.6))
            if !typing {
                SearchPlaceholder()
            } else {
                SearchText(line: state.searchLine, marked: marked)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 20))
        .padding(.horizontal, 18)
        // Narrower only when a small window leaves no room beside the buttons (`TopBarLayout`).
        // It opens out a little once something is typed, making room for it.
        .frame(minWidth: 140, idealWidth: typing ? 580 : 520, maxWidth: typing ? 580 : 520, minHeight: 50, maxHeight: 50)
        // A touch dark under the clear glass, so the white text reads over a light background too.
        .background(.black.opacity(high ? 0.5 : 0.16), in: Capsule())
        .glassSurface(Capsule(), clear: true)
        // While typing, a glow in the background's colour gathers round it.
        .shadow(color: (typing && !high ? tint ?? .white : .black).opacity(typing ? 0.35 : 0.16), radius: typing ? 18 : 8, y: typing ? 2 : 3)
        .animation(.spring(response: 0.34, dampingFraction: 0.8), value: typing)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
            SearchComposition.shared.fieldFrame = $0
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isSearchField)
        .accessibilityLabel("Search, type to filter apps")
        .accessibilityValue(state.query)
        // Where VoiceOver starts when the grid opens, as typing goes there.
        .accessibilityFocused($voiceOverFocus)
        .onChange(of: state.showCount) { voiceOverFocus = true }
    }
}

/// What's typed in the search, with its caret.
struct SearchText: View {
    @Environment(AppState.self) var state
    let line: TextLine
    let marked: String

    var body: some View {
        let chip = KeywordChip.split(state, line: line)
        // The caret floats over the join, so moving it doesn't push the text apart.
        // What an input method is still composing sits at the caret, underlined.
        // Too long to fit, the start gives way first: what was just typed stays in view.
        // An action's keyword, typed with something after it, shows as a token.
        HStack(spacing: 0) {
            if let chip {
                KeywordChip(action: chip.action, keyword: chip.keyword)
                    .padding(.trailing, 5)
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
            }
            Text(chip?.beforeCaret ?? String(line.beforeCaret))
                .truncationMode(.head)
                .layoutPriority(1)
            Text(marked).underline()
                .overlay(alignment: .trailing) { Caret().offset(x: 1.5) }
                .layoutPriority(2)
            Text(line.afterCaret)
        }
        .foregroundStyle(.white)
        .lineLimit(1)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: chip?.keyword)
    }
}

/// White text over the background: a shadow, and with Increase Contrast a dark backing, so it
/// reads over a light wallpaper or picture too.
struct Legible: ViewModifier {
    @Environment(\.colorSchemeContrast) var contrast

    func body(content: Content) -> some View {
        let high = contrast == .increased
        // A tight shadow outlines each letter; a wider, fainter one darkens around the text.
        content
            .shadow(color: .black.opacity(high ? 0.9 : 0.6), radius: 1, y: 0.5)
            .shadow(color: .black.opacity(high ? 0.6 : 0.35), radius: 3)
            .padding(.horizontal, high ? 4 : 0)
            .background {
                if high { Capsule().fill(.black.opacity(0.6)) }
            }
    }
}

struct Caret: View {
    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { ctx in
            let on = Int(ctx.date.timeIntervalSinceReferenceDate * 2) % 2 == 0
            Rectangle().fill(.white).frame(width: 2, height: 20).opacity(on ? 1 : 0)
        }
    }
}

struct PillButtonStyle: ButtonStyle {
    var prominent = false
    func makeBody(configuration: Configuration) -> some View {
        Pill(configuration: configuration, prominent: prominent)
    }

    /// A view, so it can read the contrast setting.
    struct Pill: View {
        @Environment(\.colorSchemeContrast) private var contrast
        let configuration: Configuration
        let prominent: Bool

        var body: some View {
            let high = contrast == .increased
            Group {
                if prominent {
                    configuration.label
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .background(Color.accentColor, in: Capsule())
                } else {
                    configuration.label
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        // Dark under the glass, so the button shows over a light background too.
                        .background(.black.opacity(high ? 0.5 : 0.12), in: Capsule())
                        .glassSurface(Capsule())
                }
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .overlay { if high && prominent { Capsule().strokeBorder(.white.opacity(0.6)) } }
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
            .animation(.spring(response: 0.2, dampingFraction: 0.7), value: configuration.isPressed)
        }
    }
}

struct PageTitle: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.reduceMotion) var reduceMotion
    /// A page without a title just turned to: its number shows for a moment.
    @State var landed: Int?

    var body: some View {
        let page = state.currentPage
        let title = state.query.isEmpty && state.grid.pages.indices.contains(page) ? state.grid.pages[page].title : nil
        let high = contrast == .increased
        Group {
            if let title {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white.opacity(high ? 1 : 0.9))
                    .modifier(Legible())
                    // One line: a second would spill over the search field or the icons.
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits([.isHeader, .isButton])
                    .accessibilityHint("Renames the page")
            } else if state.editing && state.query.isEmpty && state.grid.pages.indices.contains(page) {
                Text("Add Page Title")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(high ? 0.75 : 0.5))
                    .modifier(Legible())
                    .accessibilityAddTraits(.isButton)
            } else if page == 0 && state.query.isEmpty && !state.suggestions.isEmpty {
                SuggestionsRow(items: state.suggestions)
            } else if landed == page && state.query.isEmpty && state.grid.pages.indices.contains(page) {
                // Said already by the page announcement (`ToastLayer`).
                Text("Page \(page + 1) of \(state.grid.pages.count)")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white.opacity(high ? 0.9 : 0.6))
                    .modifier(Legible())
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { state.beginPageTitleEdit(page) }
        .accessibilityAction { state.beginPageTitleEdit(page) }
        .id(page)
        // The page's title rises into place as its page comes in.
        .transition(reduceMotion ? .opacity : .asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity))
        .animation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.36, dampingFraction: 0.8), value: page)
        .animation(.easeOut(duration: 0.25), value: landed)
        .onChange(of: state.currentPage) { _, new in
            // Not for the pages a drag flips through at the screen's edge: it shows its own.
            guard state.isShown, !state.drag.active, state.grid.pages.count > 1 else { return }
            landed = new
        }
        .task(id: landed) {
            guard landed != nil else { return }
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            landed = nil
        }
        .onChange(of: state.isShown) { _, shown in if !shown { landed = nil } }
    }
}
