import AppKit
import SwiftUI
import LaunchGridCore

struct ItemView: View {
    @Environment(AppState.self) var state
    @Environment(\.gridLabelsFit) var labelsFit
    @Environment(\.reduceMotion) var reduceMotion
    @Environment(\.colorSchemeContrast) var contrast
    let item: GridItem
    let iconSize: CGFloat
    var selected = false
    var focused = false
    var mergeTarget = false
    var editing = false
    /// The argument a search result for an action carries, shown under its name.
    var argument: String?
    /// The search typed, whose letters show in bold in a result's name.
    var query: String?
    /// A word under the name saying what a result is ("System Settings").
    var caption: String?
    /// How wide the line under the name may run: the top hit's is wider than its icon.
    var captionWidth: CGFloat?
    var onDelete: (() -> Void)?
    @Environment(\.tileLift) var lift
    @Environment(\.tileTilt) var tilt

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topLeading) {
                icon
                    .frame(width: iconSize, height: iconSize)
                    // Unused for a while, it loses its colour (spring cleaning).
                    .modifier(UnusedFade(amount: state.cleaningFade(item), lifted: lift != 0 || focused))
                    .modifier(IconTilt(tilt: tilt, size: iconSize))
                    .modifier(IconShadow(lift: lift, size: iconSize))
                    .background {
                        if mergeTarget && item.folder == nil {
                            RoundedRectangle(cornerRadius: iconSize * 0.26)
                                .fill(.white.opacity(0.28))
                                .frame(width: iconSize * 1.25, height: iconSize * 1.25)
                        }
                    }
                    .scaleEffect(mergeTarget && !reduceMotion ? 1.12 : 1)
                    .overlay(alignment: .bottom) {
                        if case .app(let app) = item, state.prefs.showRunningIndicator, state.isRunning(app) {
                            RunningDot(size: iconSize).offset(y: 4.5)
                                // It pops in as the app starts and shrinks away as it quits.
                                .transition(reduceMotion ? .opacity : .modifier(active: DotPop(scale: 0.1), identity: DotPop(scale: 1)))
                        }
                    }
                    .animation(.spring(response: 0.3, dampingFraction: 0.6), value: runningShown)
                    .overlay {
                        if state.launchingApps.contains(item.id) {
                            LaunchRing(size: iconSize)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        // The Dock's count, on the tile too (Settings › Appearance).
                        if let badge = state.dockBadge(item) {
                            DockBadgeView(text: badge, iconSize: iconSize)
                                .transition(reduceMotion ? .opacity : .scale(scale: 0.2).combined(with: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.32, dampingFraction: 0.55), value: state.dockBadge(item))
                    .overlay(alignment: .bottomLeading) {
                        // With no name to sit beside, at the icon's corner.
                        if isNew && !(state.prefs.showLabels && labelsFit) {
                            NewAppDot(size: max(5, min(8, iconSize * 0.1)))
                        }
                    }
                // Only on the tile under the pointer, the focused one and the selected ones: a ✕
                // on every tile at once was a wall of them. The jiggle says it's edit mode.
                if editing, let onDelete, lift != 0 || selected || focused {
                    // Smaller on small icons (a dense grid in a small window), so it doesn't hide them.
                    let badge = min(20, max(10, iconSize * 0.45))
                    Button(action: onDelete) {
                        Image(systemName: "xmark")
                            .font(.system(size: badge / 2, weight: .bold))
                            .foregroundStyle(.black.opacity(contrast == .increased ? 1 : 0.75))
                            .frame(width: badge, height: badge)
                            .background(Circle().fill(.white.opacity(0.92)))
                            .shadow(radius: 2)
                    }
                    .buttonStyle(.plain)
                    .offset(x: -badge * 0.3, y: -badge * 0.3)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
                    // Merged into the item below; its "Remove" action stands in for it.
                    .accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    // A tick at the icon's corner, so a selection reads at a glance.
                    let tick = min(24, max(12, iconSize * 0.24))
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: tick, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor)
                        .background(Circle().fill(.white).padding(tick * 0.12))
                        .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                        .offset(x: tick * 0.3, y: tick * 0.3)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.3).combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: selected)
            .animation(.spring(response: 0.22, dampingFraction: 0.75), value: editing && (lift != 0 || focused))
            .modifier(Jiggle(active: editing, seed: item.id.hashValue))
            if state.prefs.showLabels && labelsFit {
                let fontSize = GridLayout.labelFontSize(iconSize: iconSize)
                HStack(spacing: 4) {
                    if isNew { NewAppDot(size: fontSize * 0.55) }
                    (query.map { highlightedTitle(item.title, query: $0, contrast: contrast) } ?? Text(item.title))
                        .font(.system(size: fontSize))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .modifier(Legible())
                }
                .frame(maxWidth: iconSize * 1.5)
                if let argument = argument ?? caption {
                    Text(verbatim: argument)
                        .font(.system(size: Self.captionFontSize(iconSize: iconSize)))
                        .foregroundStyle(.white.opacity(contrast == .increased ? 0.95 : 0.75))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: captionWidth ?? iconSize * 1.5)
                        .modifier(Legible())
                        .padding(.top, -4)
                }
            }
        }
        .padding(6)
        .background {
            // The keyboard focus is drawn once for the grid (`FocusHalo`), so it can glide.
            // A selected tile that has it too shows the focus's stronger ring.
            if selected {
                let high = contrast == .increased
                // A glow in the icon's own colour, as the keyboard focus has, rather than a grey box.
                let glow = item.hoverTint ?? .white
                RoundedRectangle(cornerRadius: 14)
                    .fill(high ? AnyShapeStyle(.white.opacity(0.22))
                          : AnyShapeStyle(RadialGradient(colors: [glow.opacity(0.4), glow.opacity(0.12)], center: .center,
                                                         startRadius: 0, endRadius: iconSize)))
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(.white.opacity(focused ? (high ? 1 : 0.8) : 0.55), lineWidth: focused ? (high ? 3 : 2) : 1.5))
                    .overlay(RoundedRectangle(cornerRadius: 15).inset(by: -1)
                        .strokeBorder(.black.opacity(focused ? (high ? 0.7 : 0.35) : 0), lineWidth: 1))
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        // VoiceOver reads a folder's size after its name, and says an action is one.
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }

    /// The line under a name (a search result's argument or kind).
    static func captionFontSize(iconSize: CGFloat) -> CGFloat { max(10, min(12, iconSize * 0.13)) }

    /// How wide `caption` is drawn under an icon of `iconSize`, for the focus to fit round it.
    static func captionWidth(_ caption: String, iconSize: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: captionFontSize(iconSize: iconSize))
        return ceil((caption as NSString).size(withAttributes: [.font: font]).width)
    }

    var runningShown: Bool {
        if case .app(let app) = item { state.prefs.showRunningIndicator && state.isRunning(app) } else { false }
    }

    /// An app auto-add put on the grid that hasn't been opened yet.
    var isNew: Bool {
        if case .app(let app) = item { state.isNew(app) } else { false }
    }

    var accessibilityLabel: Text {
        if item.folder != nil { return Text("Folder \(item.title)") }
        // "Search GitHub — launchgrid": what Return will run.
        if let argument { return Text(verbatim: "\(item.title) — \(argument)") }
        if let caption { return Text(verbatim: "\(item.title), \(caption)") }
        return Text(verbatim: item.title)
    }

    var accessibilityValue: Text {
        switch item {
        case .folder(let f): f.sizeText
        case .action(let a):
            switch runStatus(a) {
            case .running: Text("Action, running")
            case .needsReview: Text("Action, needs review before it runs")
            case .failed: Text("Action, last run failed")
            case .unavailable: Text("Action, unavailable: \(state.unavailableReason(a) ?? "")")
            case nil: Text("Action")
            }
        case .app(let a):
            switch (state.isNew(a), state.prefs.showRunningIndicator && state.isRunning(a)) {
            case (true, true): Text("New, running")
            case (true, false): Text("New")
            case (false, true): Text("Running")
            case (false, false): Text(verbatim: "")
            }
        }
    }

    @ViewBuilder var icon: some View {
        switch item {
        case .app(let a): AppIcon(path: a.path, size: iconSize)
        case .folder(let f): FolderIcon(folder: f, size: iconSize, open: mergeTarget)
        case .action(let a):
            ActionTile(action: a, size: iconSize)
                .opacity(state.unavailableReason(a) == nil ? 1 : 0.45)
                .overlay(alignment: .bottomTrailing) { RunBadge(status: runStatus(a), size: iconSize) }
        }
    }

    func runStatus(_ action: Action) -> RunBadge.Status? {
        if state.runningActions[action.id] != nil { return .running }
        if action.needsReview { return .needsReview }
        if state.unavailableReason(action) != nil { return .unavailable }
        if let last = state.lastRun[action.id], !last.succeeded, last.ending != .stopped { return .failed }
        return nil
    }
}

struct AppIcon: View {
    @Environment(AppState.self) var state
    let path: String
    let size: CGFloat
    /// Kept here too, so an icon the cache has since let go of stays on screen.
    @State var loaded: NSImage?

    var body: some View {
        let image = IconProvider.shared.cached(path) ?? loaded
        ZStack {
            if let live = LiveIcon.kind(for: path), let style = LiveIcon.style {
                switch live {
                case .calendar: LiveCalendarIcon(size: size, style: style)
                case .clock: LiveClockIcon(size: size, style: style)
                }
            } else if let image {
                Image(nsImage: image).resizable().interpolation(.high)
                    .transition(.opacity)
            } else {
                RoundedRectangle(cornerRadius: size * 0.22).fill(.white.opacity(0.08))
                    .transition(.opacity)
            }
        }
        // An icon drawn while the grid was up fades in over its placeholder rather than pop in.
        // One already drawn shows at once: the value doesn't change.
        .animation(.easeOut(duration: 0.18), value: image != nil)
        .frame(width: size, height: size)
        .task(id: "\(path)|\(state.iconGeneration)") {
            // Returns at once from the cache.
            let image = await IconProvider.shared.icon(path)
            guard !Task.isCancelled else { return }
            if image !== loaded { loaded = image }
        }
    }
}

struct FolderIcon: View {
    @Environment(\.colorSchemeContrast) var contrast
    @Environment(\.backgroundTint) var tint
    let folder: Folder
    let size: CGFloat
    var open = false

    var body: some View {
        // The same squircle as an app icon's artwork (0.82 of its frame), so a folder sits in
        // the grid as one more icon: a pane of frosted glass, lit along its top edge, with a
        // hint of the background's colour, holding its first nine apps.
        let side = size * 0.84
        let shape = RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
        let pad = side * 0.12
        let gap = side * 0.05
        let mini = (side - pad * 2 - gap * 2) / 3
        let high = contrast == .increased
        let glow = tint ?? .white
        ZStack {
            shape
                .fill(LinearGradient(colors: [.white.opacity(open ? 0.5 : high ? 0.46 : 0.32),
                                              .white.opacity(open ? 0.34 : high ? 0.36 : 0.16)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(shape.fill(glow.opacity(tint == nil || high ? 0 : 0.14)))
                // Light catching the top edge, fading down the sides; a dark rim under it.
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(high ? 0.95 : 0.6), .white.opacity(high ? 0.6 : 0.08)],
                                                           startPoint: .top, endPoint: .bottom), lineWidth: high ? 1.5 : 1))
                .overlay(shape.inset(by: -0.5).strokeBorder(.black.opacity(high ? 0.6 : 0.16), lineWidth: 0.5))
                .frame(width: side, height: side)
                .scaleEffect(open ? 1.08 : 1)
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: open)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(mini), spacing: gap), count: 3), spacing: gap) {
                ForEach(folder.items.prefix(9)) { member in
                    switch member {
                    case .app(let app): AppIcon(path: app.path, size: mini * 1.12)
                    case .action(let action): ActionTile(action: action, size: mini * 1.12)
                    }
                }
                .frame(width: mini, height: mini)
            }
            .frame(width: side - pad * 2, height: side - pad * 2, alignment: .top)
        }
        .frame(width: size, height: size)
    }

    typealias GridItem = SwiftUI.GridItem
}

/// Gentle rotation wobble in edit mode: keyframes that repeat while `active`, upright
/// otherwise. Only the rotation is redrawn as they play, not the icon views, and
/// turning them off doesn't rebuild the icon (a repeating animation outlived later changes
/// to the angle, and rebuilding to drop it lost each icon's loaded image). Off with Reduce Motion.
struct Jiggle: ViewModifier {
    let active: Bool
    let seed: Int
    @Environment(\.reduceMotion) var reduceMotion
    @Environment(\.gridJiggles) var jiggles

    func body(content: Content) -> some View {
        let on = active && jiggles && !reduceMotion
        // Slightly different periods keep neighbours out of step.
        let period = 0.15 + Double(abs(seed) % 7) * 0.008
        content.keyframeAnimator(initialValue: 0.0, repeating: on) { view, angle in
            // Stopped keyframes keep the angle they reached: upright once edit mode ends.
            view.rotationEffect(.degrees(on ? angle : 0))
        } keyframes: { _ in
            KeyframeTrack {
                CubicKeyframe(1.6, duration: period / 2)
                CubicKeyframe(-1.6, duration: period)
                CubicKeyframe(0, duration: period / 2)
            }
        }
    }
}

/// The dragged item following the pointer. Its own view, so pointer moves re-render only
/// this layer rather than the whole overlay.
struct DragLayer: View {
    @Environment(AppState.self) var state

    var body: some View {
        if state.drag.active, let item = state.drag.primary {
            DragGhost(item: item, count: state.drag.ids.count)
                .position(state.drag.iconCenter)
                .allowsHitTesting(false)
        }
    }
}

struct DragGhost: View {
    @Environment(AppState.self) var state
    @Environment(\.reduceMotion) var reduceMotion
    let item: GridItem
    let count: Int

    var body: some View {
        // The size of the icons it's among: a folder's stay at least 24 points in a small window,
        // where a page's can be smaller. Once out of the folder, it's the page's.
        let size = state.openFolder != nil ? state.folderIconSize : state.pageIconSize
        ZStack(alignment: .topTrailing) {
            Group {
                switch item {
                case .app(let a): AppIcon(path: a.path, size: size)
                case .folder(let f): FolderIcon(folder: f, size: size)
                case .action(let a): ActionTile(action: a, size: size)
                }
            }
            .scaleEffect(1.1)
            .shadow(color: .black.opacity(0.35), radius: 12, y: 6)
            // Leaning into the move, held from above; upright with Reduce Motion.
            .rotationEffect(.degrees(reduceMotion ? 0 : state.drag.tilt), anchor: .top)
            .animation(.spring(response: 0.28, dampingFraction: 0.6), value: state.drag.tilt)
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(.red))
                    .offset(x: 8, y: -8)
            }
        }
        .opacity(0.92)
    }
}
