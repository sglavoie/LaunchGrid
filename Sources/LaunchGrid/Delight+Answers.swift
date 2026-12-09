import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Answers

/// A sum, a conversion, a time elsewhere, a colour, a date, a timestamp, a number in another
/// base or Base64 as a card under the search field: what kind of answer it is, the question,
/// the answer large, and for a time, a small clock that's light by day and dark by night, with
/// "Tomorrow" or "Yesterday" when it falls on another day; for a colour, a swatch of it.
struct AnswerCard: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    let answer: Answer

    var body: some View {
        let high = contrast == .increased
        Button { state.copyAnswer() } label: {
            HStack(spacing: 10) {
                glyph
                    .frame(width: 24, height: 24)
                Text(verbatim: answer.question)
                    .foregroundStyle(.white.opacity(high ? 0.9 : 0.7))
                Image(systemName: isArithmetic ? "equal" : "arrow.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(high ? 0.8 : 0.45))
                Text(verbatim: answer.value)
                    .font(.system(size: 20, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                if let shift = dayShift {
                    Text(shift > 0 ? "Tomorrow" : "Yesterday")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background((shift > 0 ? Color.orange : Color.purple).opacity(0.85), in: Capsule())
                }
                if let note = shownNote {
                    Text(verbatim: note)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(high ? 0.85 : 0.6))
                }
                if state.focusIndex == nil {
                    KeyHint(keys: "↩", label: Text("Copy"))
                        .padding(.leading, 4)
                }
            }
            .font(.system(size: 15))
            .lineLimit(1)
            .padding(.leading, 8).padding(.trailing, 14).padding(.vertical, 4)
            .glassSurface(Capsule())
            .overlay { if state.celebrating == .answer { Shimmer(shape: Capsule()) } }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            // The first answer ever: what Return does with it, just this once.
            if state.celebrating == .answer {
                Text("Return copies it")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .modifier(Legible())
                    .fixedSize()
                    .offset(y: 20)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.3), value: state.celebrating)
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: answer.value)
        .accessibilityLabel(Text(verbatim: "\(answer.question) = \(answer.value)\(answer.note.map { ", \($0)" } ?? "")"))
        .accessibilityHint("Copies it")
    }

    /// A sum or a number in another base is the same thing, written another way.
    private var isArithmetic: Bool { answer.kind == .arithmetic || answer.kind == .numberBase }

    private var dayShift: Int? {
        if case .time(_, _, let shift) = answer.kind, shift != 0 { shift } else { nil }
    }

    /// The note, without the day it falls on, which the badge says.
    private var shownNote: String? {
        guard let note = answer.note else { return nil }
        guard dayShift != nil else { return note }
        let trimmed = note.replacingOccurrences(of: String(localized: ", next day"), with: "")
            .replacingOccurrences(of: String(localized: ", previous day"), with: "")
        return trimmed.isEmpty ? nil : trimmed
    }

    @ViewBuilder private var glyph: some View {
        switch answer.kind {
        case .time(let hour, let minute, _):
            let day = (6..<18).contains(hour)
            ClockFace(hour: Double(hour), minute: Double(minute), second: nil,
                      face: day ? Color(red: 1, green: 0.93, blue: 0.75) : Color(red: 0.16, green: 0.18, blue: 0.4),
                      ink: day ? Color(white: 0.15) : .white, accent: .orange, numerals: false)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: day ? "sun.max.fill" : "moon.fill")
                        .font(.system(size: 10, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(day ? Color(red: 1, green: 0.62, blue: 0) : Color(red: 0.8, green: 0.84, blue: 1))
                        .shadow(color: .black.opacity(0.25), radius: 0.5)
                        .offset(x: 5, y: -4)
                }
        case .conversion(let category):
            symbolBadge(Self.symbol(for: category), hue: Self.hue(for: category))
        case .arithmetic:
            symbolBadge("plus.forwardslash.minus", hue: 0.08)
        case .color(let red, let green, let blue):
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.white.opacity(0.45), lineWidth: 1))
                .frame(width: 22, height: 22)
                .shadow(color: .black.opacity(0.25), radius: 1, y: 0.5)
        case .date:
            symbolBadge("calendar", hue: 0.97)
        case .timestamp:
            symbolBadge("calendar.badge.clock", hue: 0.68)
        case .numberBase:
            symbolBadge("number", hue: 0.42)
        case .base64:
            symbolBadge("chevron.left.forwardslash.chevron.right", hue: 0.22)
        }
    }

    private func symbolBadge(_ name: String, hue: Double) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(LinearGradient(colors: [Color(hue: hue, saturation: 0.6, brightness: 0.85),
                                                Color(hue: hue, saturation: 0.75, brightness: 0.6)],
                                       startPoint: .top, endPoint: .bottom), in: Circle())
    }

    static func symbol(for category: Answer.Category) -> String {
        switch category {
        case .length: "ruler"
        case .mass: "scalemass"
        case .temperature: "thermometer.medium"
        case .volume: "drop"
        case .speed: "gauge.with.dots.needle.67percent"
        case .data: "internaldrive"
        case .duration: "hourglass"
        case .area: "square.dashed"
        }
    }

    static func hue(for category: Answer.Category) -> Double {
        switch category {
        case .length: 0.58
        case .mass: 0.75
        case .temperature: 0.02
        case .volume: 0.52
        case .speed: 0.12
        case .data: 0.62
        case .duration: 0.85
        case .area: 0.33
        }
    }
}

// MARK: - Suggestions

/// Above the first page, when it has no title: the apps (and actions) opened most around this
/// time of day, small, to open with a click. Off unless chosen in Settings, and only once a
/// habit shows (`Usage.suggestions`). Never in place of a page's own items, which stay put.
struct SuggestionsRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    let items: [GridItem]

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(contrast == .increased ? 0.9 : 0.55))
                .modifier(Legible())
                .help("Opened around this time of day")
                .accessibilityHidden(true)
            ForEach(items) { item in
                Button { state.activate(item) } label: {
                    Group {
                        switch item {
                        case .app(let a): AppIcon(path: a.path, size: 26)
                        case .action(let a): ActionTile(action: a, size: 26)
                        case .folder(let f): FolderIcon(folder: f, size: 26)
                        }
                    }
                    .modifier(IconShadow(lift: 0, size: 26))
                }
                .buttonStyle(.plain)
                .modifier(TileMotion(enabled: true, cornerRadius: 8))
                .help(Text(verbatim: item.title))
                .accessibilityLabel(Text("Suggested: \(item.title)"))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }
}

// MARK: - Firsts

/// A band of light sweeping once across a surface: a first answer's card (`AppState.First`).
/// None with Reduce Motion.
struct Shimmer<S: Shape>: View {
    let shape: S
    @Environment(\.reduceMotion) private var reduceMotion
    @State private var phase: CGFloat = -1

    var body: some View {
        GeometryReader { geo in
            LinearGradient(colors: [.clear, .white.opacity(0.45), .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: geo.size.width * 0.45)
                .rotationEffect(.degrees(18))
                .offset(x: phase * geo.size.width * 1.2)
                .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipShape(shape)
        .blendMode(.plusLighter)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .opacity(reduceMotion ? 0 : 1)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.1).delay(0.15)) { phase = 1 }
        }
    }
}

// MARK: - Recently opened

/// In the empty rows of the last page: what was opened last, latest first, to open again with a
/// click. Small and quiet, under a caption, so it reads as a shelf rather than more of the grid.
struct RecentShelf: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    let items: [GridItem]
    let iconSize: CGFloat

    var body: some View {
        let high = contrast == .increased
        VStack(spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                Text("Opened Lately")
            }
            .font(.system(size: 12, weight: .semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(.white.opacity(high ? 0.9 : 0.5))
            .modifier(Legible())
            .accessibilityAddTraits(.isHeader)
            HStack(spacing: iconSize * 0.55) {
                ForEach(items) { item in
                    Button { state.activate(item) } label: {
                        VStack(spacing: 6) {
                            Group {
                                switch item {
                                case .app(let a): AppIcon(path: a.path, size: iconSize)
                                case .action(let a): ActionTile(action: a, size: iconSize)
                                case .folder(let f): FolderIcon(folder: f, size: iconSize)
                                }
                            }
                            .modifier(IconShadow(lift: 0, size: iconSize))
                            Text(verbatim: item.title)
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(high ? 0.95 : 0.75))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: iconSize * 1.5)
                                .modifier(Legible())
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .modifier(TileMotion(enabled: true, cornerRadius: 12, tint: item.hoverTint))
                    .contextMenu { ItemMenu(item: item) }
                    .accessibilityLabel(Text("Opened lately: \(item.title)"))
                }
            }
        }
        .padding(.horizontal, 26).padding(.vertical, 16)
        .background(.black.opacity(high ? 0.4 : 0.08), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .glassSurface(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Opened lately")
    }
}

// MARK: - System Settings

/// A System Settings pane's tile: its symbol on its colour, as in Settings' sidebar.
struct SettingsPaneGlyph: View {
    let pane: SettingsPane
    let size: CGFloat

    var body: some View {
        let side = size * 0.82
        let (r, g, b) = pane.color
        let base = Color(.sRGB, red: r, green: g, blue: b)
        ZStack {
            RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                .fill(LinearGradient(colors: [base.opacity(0.85), base], startPoint: .top, endPoint: .bottom))
                .overlay(RoundedRectangle(cornerRadius: side * 0.225, style: .continuous)
                    .strokeBorder(.white.opacity(0.2), lineWidth: 1))
            Image(systemName: NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil) == nil ? "gearshape.fill" : pane.symbol)
                .resizable()
                .scaledToFit()
                .fontWeight(.medium)
                .foregroundStyle(.white)
                .frame(width: side * 0.54, height: side * 0.54)
        }
        .frame(width: side, height: side)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The System Settings panes this Mac has, read once from the extensions in the system's
/// ExtensionKit folder (bundle IDs only). Until that's done, or if it can't be read, all.
@MainActor
enum SettingsPaneCatalog {
    private(set) static var available: [SettingsPane] = SettingsPane.all

    static func load() {
        Task.detached(priority: .utility) {
            let installed = installedIDs()
            await MainActor.run { available = SettingsPane.available(in: installed) }
        }
    }

    nonisolated static func installedIDs() -> Set<String> {
        let folder = URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        let wanted = Set(SettingsPane.all.map(\.id))
        var found = Set<String>()
        for name in names where name.hasSuffix(".appex") {
            let plist = folder.appendingPathComponent(name).appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: plist),
                  let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let id = info["CFBundleIdentifier"] as? String, wanted.contains(id) else { continue }
            found.insert(id)
        }
        return found
    }
}
