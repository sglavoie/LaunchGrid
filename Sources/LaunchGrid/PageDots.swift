import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Page dots

/// One page's dot: lit and stretched as much as that page is in view (`near`, 0–1).
struct PageDot: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast
    let page: Int
    let near: Double
    let dim: Double

    var body: some View {
        let real = state.grid.pages.indices.contains(page)
        let edge: Double = contrast == .increased ? 0.6 : 0.25
        let opacity: Double = dim + (0.95 - dim) * near
        let width: CGFloat = 8 + 14 * CGFloat(near)
        Capsule()
            .fill(.white.opacity(opacity))
            .frame(width: width, height: 8)
            // A dark edge, so the dots show on a light background too.
            .overlay(Capsule().strokeBorder(.black.opacity(edge), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.35), radius: 1.5)
            .overlay(alignment: .top) {
                // ⌘ held: ⌘ and this number goes to that page.
                if state.commandHeld && page < 9 && real {
                    KeyBadge(text: "\(page + 1)").fixedSize().offset(y: -22)
                }
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: state.commandHeld)
            .padding(4)
            .contentShape(Capsule().inset(by: -4))
            .onTapGesture { state.goToPage(page) }
            .help(help(real: real))
            .accessibilityLabel(label(real: real))
            .accessibilityAddTraits(page == state.currentPage ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { state.goToPage(page) }
    }

    var title: String? {
        state.grid.pages.indices.contains(page) ? state.grid.pages[page].title : nil
    }

    func help(real: Bool) -> Text {
        guard real else { return Text("New page") }
        if let title { return Text(verbatim: title) }
        return Text("Page \(page + 1)")
    }

    func label(real: Bool) -> Text {
        guard real else { return Text("New page") }
        if let title { return Text("Page \(page + 1), \(title)") }
        return Text("Page \(page + 1)")
    }
}

struct PageDots: View {
    @Environment(AppState.self) var state
    @Environment(\.colorSchemeContrast) var contrast

    var body: some View {
        let count = state.query.isEmpty ? state.grid.pages.count + (state.showsVirtualPage ? 1 : 0) : 0
        // Where the pages are, in pages: follows a swipe as it goes, so the lit dot stretches
        // toward the page coming in and settles there.
        let width = max(state.drag.pagerSize.width, 1)
        let at = Double(state.currentPage) - Double(state.swipeOffset / width)
        let dim = contrast == .increased ? 0.6 : 0.35
        HStack(spacing: 10) {
            if count > 1 {
                ForEach(0..<count, id: \.self) { p in
                    PageDot(page: p, near: max(0, 1 - abs(Double(p) - at)), dim: dim)
                }
            } else if !state.query.isEmpty && state.searchPageCount > 1 {
                Button {
                    state.flipPage(-1)
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(state.searchPage == 0)
                .accessibilityLabel(Text("Previous search results"))

                Text("Results \(state.searchPage + 1) of \(state.searchPageCount)")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(contrast == .increased ? 0.9 : 0.6))
                    .modifier(Legible())

                Button {
                    state.flipPage(1)
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(state.searchPage == state.searchPageCount - 1)
                .accessibilityLabel(Text("Next search results"))
            }
        }
        .buttonStyle(.plain)
    }
}
