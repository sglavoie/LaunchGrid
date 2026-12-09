import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Background

/// The background coming in as the grid shows: it fades in over the desktop, which seems to
/// blur as it does, and a picture settles from slightly larger, as if the desktop drew back.
/// Hiding reverses it. With Reduce Motion, it only fades.
struct BackgroundEntrance: ViewModifier {
    /// Whether it zooms too: a picture does; a blur of what's behind the window or a flat
    /// colour shows no difference.
    let zooms: Bool
    @Environment(AppState.self) private var state
    @Environment(\.reduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // Hiding to open an item, the window's own fade takes it, with the opened tile's zoom.
        let shown = state.isShown || state.launchingID != nil
        content
            .scaleEffect(zooms && !reduceMotion && !state.isShown ? 1.06 : 1, anchor: anchor)
            .opacity(shown ? 1 : 0)
            .animation(state.isShown ? .easeOut(duration: Self.duration) : .easeIn(duration: 0.12), value: state.isShown)
    }

    static let duration: TimeInterval = 0.32

    /// Where the grid was called from, as a point in the window: the picture draws back toward it.
    private var anchor: UnitPoint {
        guard let o = state.showOrigin, state.drag.rootSize.width > 0, state.drag.rootSize.height > 0 else { return .center }
        return UnitPoint(x: o.x / state.drag.rootSize.width, y: o.y / state.drag.rootSize.height)
    }
}

/// Where the pointer is over the overlay, from -1 to 1 each way from its middle, while the grid
/// is up: the background picture drifts against it (`Parallax`), so the grid seems to float a
/// little above it. Read from the overlay's own mouse-moved events only.
@MainActor @Observable
final class PointerDrift {
    static let shared = PointerDrift()
    private(set) var position: CGPoint = .zero
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private weak var window: NSWindow?

    /// Follows the pointer over `window` until `stop`.
    func start(_ window: NSWindow) {
        self.window = window
        window.acceptsMouseMovedEvents = true
        update()
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] event in
            if event.window === self?.window { self?.update() }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func update() {
        guard let frame = window?.frame, frame.width > 0, frame.height > 0 else { return }
        let m = NSEvent.mouseLocation
        let x = max(-1, min(1, (m.x - frame.midX) / (frame.width / 2)))
        // Down the screen is positive, as in SwiftUI.
        let y = max(-1, min(1, (frame.midY - m.y) / (frame.height / 2)))
        // Steps of a hundredth: a still hand doesn't redraw the background.
        let next = CGPoint(x: (x * 100).rounded() / 100, y: (y * 100).rounded() / 100)
        if next != position { position = next }
    }
}

/// A picture background drifts a little as the pages turn, slower than the icons, so the grid
/// seems to float over it. It follows a swipe as it goes, and drifts a little against the
/// pointer (`PointerDrift`). Still with Reduce Motion.
struct Parallax: ViewModifier {
    @Environment(AppState.self) private var state
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let pages = state.query.isEmpty ? state.grid.pages.count : 1
        let offset = reduceMotion ? 0 : Self.offset(page: state.currentPage, swipe: state.swipeOffset,
                                                    pageWidth: state.drag.pagerSize.width, pages: pages)
        let reach = reduceMotion ? 0 : Self.reach(pages: pages) + Self.pointerReach
        let pointer = reduceMotion ? .zero : PointerDrift.shared.position
        content
            // Just large enough that neither edge comes into view at the first or last page,
            // nor with the pointer at a corner.
            .scaleEffect(width > 0 && reach > 0 ? 1 + 2 * (reach + 4) / width : 1)
            .offset(x: -pointer.x * Self.pointerReach, y: -pointer.y * Self.pointerReach)
            .animation(.spring(response: 1.1, dampingFraction: 0.9), value: pointer)
            .offset(x: offset)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// How far the pointer at an edge moves the picture the other way.
    static let pointerReach: CGFloat = 10

    /// How far the picture moves for each page: less the more pages there are, so the whole
    /// run stays within a few percent of the screen.
    static func travel(pages: Int) -> CGFloat { pages < 2 ? 0 : min(18, 90 / CGFloat(pages - 1)) }

    /// The furthest it goes from the middle, either way.
    static func reach(pages: Int) -> CGFloat { CGFloat(max(pages - 1, 0)) / 2 * travel(pages: pages) }

    /// Where the picture is for the page shown and the swipe under way: the middle page leaves
    /// it centred, earlier ones move it right, later ones left. Past either end (the swipe's
    /// rubber band), it goes only a little further.
    static func offset(page: Int, swipe: CGFloat, pageWidth: CGFloat, pages: Int) -> CGFloat {
        guard pages > 1 else { return 0 }
        let at = Double(page) - Double(swipe / max(pageWidth, 1))
        let clamped = min(max(at, -0.25), Double(pages - 1) + 0.25)
        return -CGFloat(clamped - Double(pages - 1) / 2) * travel(pages: pages)
    }
}

// MARK: - New apps

/// The blue dot beside a newly installed app's name, as Launchpad shows, until it's opened.
struct NewAppDot: View {
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(Color(red: 0.25, green: 0.6, blue: 1))
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(0.45), radius: 1)
            .accessibilityHidden(true)
    }
}

extension GridItem {
    /// The colour its hover glow takes: an app icon's own, an action glyph's hue; none for a
    /// folder or a picture.
    @MainActor var hoverTint: Color? {
        switch self {
        case .app(let a):
            IconProvider.shared.tint(a.path).map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue) }
        case .action(let a):
            if case .image = a.icon { nil } else { Color(hue: ActionTile.hue(for: a.id), saturation: 0.6, brightness: 0.95) }
        case .folder: nil
        }
    }
}

extension GridItem {
    /// The hue (0..<1) a colour sort places it by: an app icon's own colour, an action
    /// glyph's hue, a folder by its first app with a colour; nil for a grey one, a picture,
    /// or an icon not drawn yet.
    @MainActor var colourHue: Double? {
        switch self {
        case .app(let a): Self.hue(ofIconAt: a.path)
        case .action(let a): Self.hue(of: a)
        case .folder(let f):
            f.items.lazy.compactMap { member -> Double? in
                switch member {
                case .app(let a): Self.hue(ofIconAt: a.path)
                case .action(let a): Self.hue(of: a)
                }
            }.first
        }
    }

    @MainActor private static func hue(ofIconAt path: String) -> Double? {
        guard let t = IconProvider.shared.tint(path) else { return nil }
        var h: CGFloat = 0, s: CGFloat = 0, v: CGFloat = 0, a: CGFloat = 0
        NSColor(srgbRed: t.red, green: t.green, blue: t.blue, alpha: 1).getHue(&h, saturation: &s, brightness: &v, alpha: &a)
        return Double(h)
    }

    @MainActor private static func hue(of action: Action) -> Double? {
        if case .image = action.icon { return nil }
        return ActionTile.hue(for: action.id)
    }
}

// MARK: - Folder peek

/// What's in a folder, fanned out over its tile while the pointer rests on it: its first apps,
/// larger than the tile's thumbnails, and how many there are. VoiceOver reads the count on
/// the tile itself.
struct FolderPeek: View {
    let folder: Folder
    @Environment(\.colorSchemeContrast) private var contrast

    static let shown = 8

    var body: some View {
        let members = Array(folder.items.prefix(Self.shown))
        let more = folder.items.count - members.count
        VStack(spacing: 8) {
            LazyVGrid(columns: Array(repeating: SwiftUI.GridItem(.fixed(36), spacing: 8), count: min(4, max(members.count, 1))), spacing: 8) {
                ForEach(Array(members.enumerated()), id: \.element.id) { i, member in
                    Group {
                        switch member {
                        case .app(let app): AppIcon(path: app.path, size: 36)
                        case .action(let action): ActionTile(action: action, size: 36)
                        }
                    }
                    .modifier(PeekFan(order: i))
                }
            }
            Text(more > 0 ? "\(folder.name) · \(more) more" : folder.name)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.8))
                .lineLimit(1)
        }
        .padding(10)
        .glassSurface(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Each icon in a folder's peek comes out a moment after the one before. Still with Reduce Motion.
private struct PeekFan: ViewModifier {
    let order: Int
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var out = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(out || reduceMotion ? 1 : 0.5)
            .opacity(out || reduceMotion ? 1 : 0)
            .onAppear {
                withAnimation(.spring(response: 0.32, dampingFraction: 0.7).delay(Double(order) * 0.025)) { out = true }
            }
    }
}

// MARK: - Launching

/// A ring turning around an app opened behind the grid until it has finished launching: the
/// Dock's bouncing icon, which the grid covers. Shown only once a launch takes a moment, so an
/// app already running doesn't flash it. A steady ring with Reduce Motion.
struct LaunchRing: View {
    let size: CGFloat
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var turning = false

    var body: some View {
        ZStack {
            Circle().stroke(.white.opacity(0.18), lineWidth: 2.5)
            Circle()
                .trim(from: 0, to: reduceMotion ? 1 : 0.28)
                .stroke(.white.opacity(0.9), style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(turning ? 360 : 0))
        }
        .frame(width: size * 1.12, height: size * 1.12)
        .shadow(color: .black.opacity(0.4), radius: 2)
        .opacity(visible ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task {
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { visible = true }
            guard !reduceMotion else { return }
            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { turning = true }
        }
    }
}
