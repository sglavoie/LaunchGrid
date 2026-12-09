import AppKit
import SwiftUI
import LaunchGridCore

// Small things that make the grid feel finished: one glass surface for everything that floats
// over it, the keyboard focus gliding from tile to tile, the Calendar and Clock icons showing
// today's date and the time as the Dock's do, answers shown as cards, the apps you open around
// this time of day, and System Settings panes found by search.

// MARK: - Glass

/// What floats over the grid (the search field, buttons, messages, tips, the open folder) on
/// one surface: Liquid Glass from macOS 26, a material before it. With Increase Contrast,
/// a clear edge.
struct GlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    /// The clearer glass (macOS 26), for a surface that should feel light rather than a slab,
    /// with its edge lit from above.
    var clear = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.backgroundTint) private var tint

    func body(content: Content) -> some View {
        let high = contrast == .increased
        // A hint of the background's colour, but none with Increase Contrast, which asks for
        // plain surfaces.
        let hint = high ? nil : tint
        Group {
            if #available(macOS 26.0, *) {
                let glass: Glass = clear ? .clear : .regular
                content.glassEffect(hint.map { glass.tint($0.opacity(clear ? 0.22 : 0.3)) } ?? glass, in: shape)
            } else {
                content
                    .background { if let hint { shape.fill(hint.opacity(0.18)) } }
                    .background(.ultraThinMaterial, in: shape)
            }
        }
        .animation(.easeInOut(duration: 0.4), value: tint)
        .overlay {
            if clear && !high {
                shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.08)], startPoint: .top, endPoint: .bottom),
                                   lineWidth: 1)
            } else {
                shape.strokeBorder(.white.opacity(high ? 0.55 : 0.12), lineWidth: high ? 1 : 0.5)
            }
        }
    }
}

extension View {
    func glassSurface<S: InsettableShape>(_ shape: S, clear: Bool = false) -> some View {
        modifier(GlassSurface(shape: shape, clear: clear))
    }
}

// MARK: - Keyboard focus

/// The keyboard focus: a soft glow in the focused icon's own colour with a light edge, one for
/// the whole grid, so it glides from tile to tile as the arrow keys move it instead of jumping.
/// With Increase Contrast, a bold edge with a dark rim, readable on any background.
struct FocusHalo: View {
    let center: CGPoint
    let size: CGSize
    let tint: Color?
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.reduceMotion) private var reduceMotion

    static let cornerRadius: CGFloat = 16

    /// 16 points around an ordinary tile, rounder around a large one.
    static func cornerRadius(for size: CGSize) -> CGFloat {
        max(cornerRadius, min(size.width, size.height) * 0.17)
    }

    var body: some View {
        let high = contrast == .increased
        // Rounder as it grows, so the top hit's large focus is a soft pane, not a box.
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius(for: size), style: .continuous)
        let glow = tint ?? .white
        // Lit from above: the edge is bright along the top and fades down the sides, as the
        // glass surfaces' are.
        let edge = high ? AnyShapeStyle(.white)
            : AnyShapeStyle(LinearGradient(colors: [.white.opacity(0.85), .white.opacity(0.3), glow.opacity(0.35)],
                                           startPoint: .top, endPoint: .bottom))
        shape
            .fill(RadialGradient(colors: [glow.opacity(high ? 0.45 : 0.36), glow.opacity(high ? 0.2 : 0.1)],
                                 center: .center, startRadius: 0, endRadius: max(size.width, size.height) * 0.6))
            .overlay(shape.fill(LinearGradient(colors: [.white.opacity(high ? 0.16 : 0.12), .white.opacity(high ? 0.16 : 0.02)],
                                               startPoint: .top, endPoint: .bottom)))
            .overlay(shape.strokeBorder(edge, lineWidth: high ? 3 : 1.25))
            .overlay(shape.inset(by: -1).strokeBorder(.black.opacity(high ? 0.7 : 0.18), lineWidth: 1))
            .shadow(color: glow.opacity(high ? 0 : 0.5), radius: 18)
            .frame(width: size.width, height: size.height)
            // The focused tile flying to its window takes its focus along: no empty ring behind.
            .opacity(state.launchFlight == nil ? 1 : 0)
            .position(center)
            .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.82), value: center)
            .animation(.easeOut(duration: 0.2), value: tint)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
    }

    /// Around a tile of `iconSize` in a cell of `cell`: the icon, its name under it when shown,
    /// and a margin, never wider than the cell.
    /// `caption`: a second line under the name (a search result's argument or kind), which
    /// the focus is tall enough for and, as far as the cell allows, wide enough for.
    static func size(iconSize: CGFloat, labels: Bool, cell: CGSize, caption: String? = nil) -> CGSize {
        let caption = labels ? caption : nil
        let height = iconSize + 14 + (labels ? GridLayout.labelHeight(iconSize: iconSize) : 0)
            + (caption != nil ? SearchLayout.captionHeight(iconSize: iconSize) : 0)
        var width = max(iconSize * 1.38, iconSize + 20)
        if let caption { width = max(width, ItemView.captionWidth(caption, iconSize: iconSize) + 24) }
        return CGSize(width: min(cell.width - 4, width), height: min(cell.height, height))
    }
}

// MARK: - Lift

extension EnvironmentValues {
    /// How a tile is held: lifted under the pointer (1), pressed in (-1) or at rest (0), for
    /// its icon's shadow (`TileMotion` sets it, `ItemView` draws it).
    @Entry var tileLift: Int = 0
    /// Where the pointer is over a lifted tile, -1...1 across and down; zero when it isn't
    /// (`TileMotion` sets it, `IconTilt` leans the icon toward it).
    @Entry var tileTilt: CGPoint = .zero
    /// The background's colour for the glass to take on (`GlassSurface`), when the setting is on.
    @Entry var backgroundTint: Color? = nil
}

/// The soft shadow under an icon, which spreads and drops as the tile lifts under the
/// pointer and tightens as it's pressed, so the lift reads as height. One blurred picture
/// made once and scaled, rather than a shadow worked out for every icon on every frame, which
/// slowed the grid's showing. At rest with Reduce Motion.
/// A lifted icon leaning toward the pointer, as a card would under a finger, with a light
/// sliding across its face where the pointer is. Only under the pointer, never with Reduce
/// Motion (`TileMotion` leaves `tileTilt` at zero then).
struct IconTilt: ViewModifier {
    let tilt: CGPoint
    let size: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    /// The most it leans, in degrees.
    static let maxAngle: Double = 10

    func body(content: Content) -> some View {
        let on = tilt != .zero
        // The artwork's rounded square inside the icon's frame (0.82 of it), for the light.
        let art = RoundedRectangle(cornerRadius: size * 0.82 * 0.225, style: .continuous)
        content
            .overlay {
                if on && contrast != .increased {
                    art.fill(RadialGradient(colors: [.white.opacity(0.2), .white.opacity(0)],
                                            center: UnitPoint(x: 0.5 + tilt.x * 0.5, y: 0.5 + tilt.y * 0.5),
                                            startRadius: 0, endRadius: size * 0.5))
                        .frame(width: size * 0.82, height: size * 0.82)
                        .blendMode(.plusLighter)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            // Its edge under the pointer comes toward you.
            .rotation3DEffect(.degrees(Double(-tilt.y) * Self.maxAngle), axis: (x: 1, y: 0, z: 0), perspective: 0.6)
            .rotation3DEffect(.degrees(Double(tilt.x) * Self.maxAngle), axis: (x: 0, y: 1, z: 0), perspective: 0.6)
            .animation(.spring(response: on ? 0.22 : 0.45, dampingFraction: on ? 0.85 : 0.6), value: tilt)
    }
}

struct IconShadow: ViewModifier {
    let lift: Int
    let size: CGFloat
    @Environment(\.reduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let (opacity, scale, y): (Double, CGFloat, CGFloat) = switch reduceMotion ? 0 : lift {
        case 1: (0.62, 1.12, 0.09)
        case -1: (0.5, 0.94, 0.015)
        default: (0.5, 1, 0.035)
        }
        content
            .background {
                if size > 0 {
                    Image(nsImage: Self.picture)
                        .resizable()
                        .frame(width: size * Self.reach * scale, height: size * Self.reach * scale)
                        .offset(y: size * y)
                        .opacity(opacity)
                        .allowsHitTesting(false)
                        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: lift)
                }
            }
    }

    /// The picture's size over the icon's: its shape is the icon's artwork (0.82 of the icon's
    /// frame) drawn at `Self.shape` of the picture.
    private static let shape: CGFloat = 0.6
    private static let reach: CGFloat = 0.82 / shape

    /// A blurred rounded square, black fading out, drawn once.
    private static let picture: NSImage = {
        let side = 256
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            let w = CGFloat(side) * shape
            let rect = CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - w) / 2, width: w, height: w)
            // The shape is drawn far off to one side; only its shadow, cast back, lands here.
            let shadow = NSShadow()
            shadow.shadowColor = .black
            shadow.shadowBlurRadius = CGFloat(side) * 0.07
            shadow.shadowOffset = NSSize(width: CGFloat(side) * 4, height: 0)
            shadow.set()
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect.offsetBy(dx: -CGFloat(side) * 4, dy: 0), xRadius: w * 0.225, yRadius: w * 0.225).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        let image = NSImage(size: NSSize(width: side / 2, height: side / 2))
        image.addRepresentation(rep)
        return image
    }()
}

// MARK: - Live icons

/// The Calendar and Clock icons drawn live, as the Dock draws them: today's date, and the
/// time with its second hand turning. Only in the Default and Dark icon styles, whose look
/// they follow; Clear and Tinted icons stay as macOS draws them.
enum LiveIcon {
    case calendar, clock

    /// Bundle IDs by path, looked up once: every icon view asks.
    @MainActor private static var bundleIDs: [String: String?] = [:]

    @MainActor static func kind(for path: String) -> LiveIcon? {
        guard path.hasSuffix("/Calendar.app") || path.hasSuffix("/Clock.app") else { return nil }
        let id: String?
        if let known = bundleIDs[path] {
            id = known
        } else {
            id = Bundle(path: path)?.bundleIdentifier
            bundleIDs[path] = id
        }
        switch id {
        case "com.apple.iCal": return .calendar
        case "com.apple.clock": return .clock
        default: return nil
        }
    }

    enum Style { case light, dark }

    /// The icon style chosen in System Settings › Appearance, when live icons follow it.
    static var style: Style? {
        #if !APP_STORE
        // For the debug scripts, without changing the Mac's setting: dark, light or none.
        if let forced = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_LIVE_STYLE"] {
            return forced == "dark" ? .dark : forced == "light" ? .light : nil
        }
        #endif
        return style(forTheme: UserDefaults.standard.string(forKey: "AppleIconAppearanceTheme") ?? "")
    }

    /// The style for a value of `AppleIconAppearanceTheme` ("RegularDark", "ClearLight"…;
    /// none for the Default style).
    static func style(forTheme theme: String) -> Style? {
        if theme.contains("Clear") || theme.contains("Tinted") { return nil }
        return theme.contains("Dark") ? .dark : .light
    }
}

/// The shape of a macOS app icon's artwork inside its frame, as `ActionGlyph` draws it.
private struct IconTile<Content: View>: View {
    let size: CGFloat
    let style: LiveIcon.Style
    @ViewBuilder let content: (CGFloat) -> Content

    var body: some View {
        let side = size * 0.82
        let shape = RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
        ZStack {
            shape.fill(style == .dark
                       ? LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom)
                       : LinearGradient(colors: [.white, Color(white: 0.9)], startPoint: .top, endPoint: .bottom))
            shape.strokeBorder(.white.opacity(style == .dark ? 0.14 : 0.5), lineWidth: max(0.5, size / 200))
            content(side)
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .frame(width: size, height: size)
    }
}

/// Today's weekday and date, in Calendar's red and black (white in the Dark style).
struct LiveCalendarIcon: View {
    let size: CGFloat
    let style: LiveIcon.Style

    var body: some View {
        TimelineView(.everyMinute) { context in
            IconTile(size: size, style: style) { side in
                VStack(spacing: -side * 0.04) {
                    Text(context.date.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.system(size: side * 0.16, weight: .semibold))
                        .foregroundStyle(Color(red: 1, green: 0.23, blue: 0.19))
                    Text(context.date.formatted(.dateTime.day()))
                        .font(.system(size: side * 0.52, weight: .light))
                        .foregroundStyle(style == .dark ? .white : Color(white: 0.12))
                        .monospacedDigit()
                }
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.top, side * 0.02)
            }
        }
    }
}

/// The time now on a clock face, the second hand turning while the grid is shown.
struct LiveClockIcon: View {
    @Environment(AppState.self) private var state
    @Environment(\.reduceMotion) private var reduceMotion
    let size: CGFloat
    let style: LiveIcon.Style

    var body: some View {
        // Once a minute while hidden, or with Reduce Motion (no second hand then).
        let ticking = state.isShown && !reduceMotion && size >= 32
        TimelineView(.periodic(from: .now, by: ticking ? 1 : 60)) { context in
            let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: context.date)
            IconTile(size: size, style: style) { side in
                ClockFace(hour: Double(parts.hour ?? 0), minute: Double(parts.minute ?? 0),
                          second: ticking ? Double(parts.second ?? 0) : nil,
                          face: style == .dark ? Color(white: 0.1) : .white,
                          ink: style == .dark ? .white : Color(white: 0.1),
                          accent: Color(red: 1, green: 0.58, blue: 0), numerals: side >= 40)
                    .padding(side * 0.07)
            }
        }
    }
}

/// An analogue clock face: ticks (and numerals when there's room), hour and minute hands and,
/// given one, a second hand.
struct ClockFace: View {
    let hour: Double
    let minute: Double
    var second: Double?
    let face: Color
    let ink: Color
    let accent: Color
    var numerals = true

    var body: some View {
        Canvas { ctx, size in
            let r = min(size.width, size.height) / 2
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)), with: .color(face))
            func point(_ turn: Double, _ length: CGFloat) -> CGPoint {
                let a = turn * 2 * .pi
                return CGPoint(x: c.x + sin(a) * length, y: c.y - cos(a) * length)
            }
            for i in 0..<60 {
                let major = i % 5 == 0
                if !major && r < 30 { continue }
                var tick = Path()
                tick.move(to: point(Double(i) / 60, r * (major ? 0.8 : 0.86)))
                tick.addLine(to: point(Double(i) / 60, r * 0.92))
                ctx.stroke(tick, with: .color(ink.opacity(major ? 0.75 : 0.3)), lineWidth: major ? r * 0.035 : r * 0.015)
            }
            if numerals {
                for (i, n) in [12, 3, 6, 9].enumerated() {
                    let text = Text(verbatim: "\(n)").font(.system(size: r * 0.24, weight: .medium)).foregroundColor(ink.opacity(0.85))
                    ctx.draw(text, at: point(Double(i) / 4, r * 0.6))
                }
            }
            func hand(_ turn: Double, _ length: CGFloat, _ width: CGFloat, _ color: Color, tail: CGFloat = 0.1) {
                var p = Path()
                p.move(to: point(turn + 0.5, r * tail))
                p.addLine(to: point(turn, length))
                ctx.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: width, lineCap: .round))
            }
            let m = minute + (second ?? 0) / 60
            hand((hour.truncatingRemainder(dividingBy: 12) + m / 60) / 12, r * 0.5, r * 0.085, ink)
            hand(m / 60, r * 0.76, r * 0.06, ink)
            if let second { hand(second / 60, r * 0.84, max(1, r * 0.022), accent, tail: 0.2) }
            let dot = r * 0.07
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - dot, y: c.y - dot, width: dot * 2, height: dot * 2)),
                     with: .color(second == nil ? ink : accent))
        }
    }
}
