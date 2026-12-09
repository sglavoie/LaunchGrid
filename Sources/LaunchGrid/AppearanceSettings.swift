import AppKit
import Carbon.HIToolbox
import SwiftUI
import LaunchGridCore

struct AppearanceSettings: View {
    @Environment(AppState.self) private var state
    @Environment(\.libraryActions) private var actions
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    /// Why the picture chosen can't be shown (the blurred desktop shows instead), or nil.
    @State var pictureProblem: String?
    /// Bumped on each pick, so picking the same file again looks at it again.
    @State var picks = 0

    var body: some View {
        @Bindable var prefs = state.prefs
        Form {
            Section("Window") {
                Picker("Mode", selection: $prefs.windowMode) {
                    ForEach(WindowMode.allCases) { Text($0.label).tag($0) }
                }
                .onChange(of: prefs.windowMode) { actions?.windowModeChanged() }
                if prefs.windowMode == .window {
                    Text("The window's size and position are remembered for each display.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Background") {
                Picker("Style", selection: $prefs.background) {
                    ForEach(BackgroundStyle.allCases) { style in
                        Text(style.label).tag(style)
                    }
                }
                if prefs.background == .glass, ProcessInfo.processInfo.operatingSystemVersion.majorVersion < 26 {
                    Text("Liquid Glass needs macOS 26; a blur is used instead.").font(.caption).foregroundStyle(.secondary)
                }
                if prefs.background == .solid {
                    ColorPicker("Colour", selection: Binding(
                        get: { Color(nsColor: prefs.solidColor) },
                        set: { prefs.solidColor = NSColor($0) }
                    ), supportsOpacity: false)
                    // Under 3:1 contrast with white, the grid's text colour.
                    if prefs.solidColor.luminance > 0.3 {
                        Text("App names and the search field are white, so they're hard to read on a light colour.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if prefs.background == .image {
                    LabeledContent("Image") {
                        HStack {
                            Text(prefs.customImagePath.map { ($0 as NSString).lastPathComponent } ?? String(localized: "None"))
                                .foregroundStyle(.secondary)
                            Button("Choose…") { chooseImage() }
                        }
                    }
                }
                if let pictureProblem, prefs.background == .image || prefs.background == .wallpaper {
                    WarningCaption(Text(pictureProblem))
                }
                if prefs.background == .wallpaper || prefs.background == .image {
                    // Whole steps: each radius is blurred and cached separately.
                    ValueSlider(title: "Blur", value: $prefs.blurRadius, range: 0...60, step: 1,
                                valueText: String(localized: "\(Int(prefs.blurRadius)) pt"))
                }
                if prefs.background == .solid {
                    // Shows how see-through the colour really is, not the setting's raw value.
                    ValueSlider(title: "Transparency", value: $prefs.backgroundOpacity, range: 0...0.9,
                                valueText: percent(1 - BackgroundView.solidOpacity(prefs.backgroundOpacity, reduceTransparency: reduceTransparency)))
                        .disabled(reduceTransparency)
                    if reduceTransparency {
                        Text("Reduce Transparency is on in Accessibility settings, so the colour is opaque.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    ValueSlider(title: "Dimming", value: $prefs.backgroundOpacity, range: 0...0.9, valueText: percent(prefs.backgroundOpacity))
                    // The blur (material) is always dark; these show what's behind them.
                    if prefs.background != .material && prefs.backgroundOpacity < 0.15 {
                        Text("With little dimming, white text can be hard to read over a light picture or window.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                Toggle("Tint the glass with the background's colour", isOn: $prefs.tintFromBackground)
                Text("The search field, buttons, folders and messages take on a hint of the wallpaper's colour, or the picture's.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Icons") {
                ValueSlider(title: "Icon size", value: $prefs.iconScale, range: 0.6...1.4, valueText: percent(prefs.iconScale))
                Toggle("Show app names", isOn: $prefs.showLabels)
                Toggle("Show a dot under running apps", isOn: $prefs.showRunningIndicator)
                #if !APP_STORE
                DockBadgesSetting(prefs: prefs)
                #endif
            }
            Section("Motion") {
                Toggle("Reduce motion", isOn: $prefs.reduceMotion)
                Text("No sliding, zooming or fading: pages, folders and the grid itself change at once.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Sound") {
                Toggle("Play sounds", isOn: $prefs.playSounds)
                    .onChange(of: prefs.playSounds) { _, on in if on { Sounds.play(.folder) } }
                Text("Soft sounds as the grid shows, a page turns, a folder forms and an icon lands. Silent when interface sound effects are off in System Settings › Sound.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .task(id: "\(prefs.background)|\(prefs.customImagePath ?? "")|\(picks)|\(state.screenID)") {
            pictureProblem = await Self.pictureProblem(prefs.background, customImage: prefs.customImagePath,
                                                       screenID: state.screenID)
        }
    }

    func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(0)))
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            if PickedFileAccess.replaceImage(with: url, prefs: state.prefs) { picks += 1 }
        }
    }

    /// Without this, a picture that can't be read silently shows as the blurred desktop.
    /// The wallpaper is the one of the display the grid opens on (`screenID`), as the grid shows it.
    static func pictureProblem(_ style: BackgroundStyle, customImage: String?, screenID: CGDirectDisplayID) async -> String? {
        switch style {
        case .image:
            guard let path = customImage else { return nil }
            let url = URL(fileURLWithPath: path)
            // Both off the main thread: a drive that stopped answering would hang Settings.
            let (readable, exists) = await Disk.run {
                BackgroundPicture.isReadable(url) ? (true, true) : (false, FileManager.default.fileExists(atPath: path))
            }
            guard !readable else { return nil }
            return exists
                ? String(localized: "This picture can't be read, so the blurred desktop is shown instead. Choose it again, or another one.")
                : String(localized: "This picture is no longer there (moved, deleted or on a disconnected drive), so the blurred desktop is shown instead.")
        case .wallpaper:
            guard let url = BackgroundPicture.screen(screenID).flatMap(BackgroundPicture.wallpaperURL) else { return nil }
            guard await !Disk.run({ BackgroundPicture.isReadable(url) }) else { return nil }
            return Sandbox.isActive
                ? String(localized: "This version of LaunchGrid isn't allowed to read your desktop picture, so the blurred desktop is shown instead. To use the picture, choose its file with Custom Image.")
                : String(localized: "Your desktop picture can't be read, so the blurred desktop is shown instead.")
        default:
            return nil
        }
    }
}

/// A slider with its value beside it, which VoiceOver reads too.
struct ValueSlider: View {
    let title: LocalizedStringKey
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double?
    let valueText: String

    var body: some View {
        LabeledContent(title) {
            HStack {
                Group {
                    if let step { Slider(value: $value, in: range, step: step) } else { Slider(value: $value, in: range) }
                }
                .accessibilityLabel(Text(title))
                .accessibilityValue(valueText)
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
    }
}

struct LayoutSettings: View {
    @Environment(AppState.self) private var state
    @State var rows = 5
    @State var columns = 7
    @State var confirm = false
    @State var confirmSort = false
    /// Confirms a sort here, where the grid isn't in view.
    @State var sortStatus: String?

    var body: some View {
        @Bindable var prefs = state.prefs
        let grid = state.grid
        let preview = grid.resized(rows: rows, columns: columns)
        let after = preview.pages.count
        let moves = grid.pagesDiffer(from: preview)
        Form {
            Section("Grid size") {
                // Widened to take in the grid's own size, which a loaded file can set anywhere in
                // 1...50: a step from outside the usual range would snap it into that range.
                Stepper("Rows: \(rows)", value: $rows, in: min(2, grid.rows)...max(12, grid.rows))
                Stepper("Columns: \(columns)", value: $columns, in: min(3, grid.columns)...max(16, grid.columns))
                // A size made for this display: more columns on a wide one, fewer gaps.
                let fit = state.suggestedGridSize
                if (fit.rows, fit.columns) != (rows, columns) {
                    HStack {
                        Text("\(fit.rows) × \(fit.columns) fits this display best.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Use \(fit.rows) × \(fit.columns)") { rows = fit.rows; columns = fit.columns }
                    }
                }
                if rows != grid.rows || columns != grid.columns {
                    let message = after != grid.pages.count ? Text("Items re-flow to fill each page in order: \(grid.pages.count) → \(after) pages.")
                        : moves ? Text("Items re-flow to fill each page in order, so some move to another page.")
                        : Text("Every item stays on its page.")
                    if moves {
                        WarningCaption(message)
                    } else {
                        message.font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Spacer()
                        Button("Revert") { rows = grid.rows; columns = grid.columns }
                        Button("Apply") {
                            if moves { confirm = true } else { apply() }
                        }
                        .keyboardShortcut(.defaultAction)
                    }
                }
            }
            Section("Sorting") {
                Picker("Folders when sorting", selection: $prefs.folderPlacement) {
                    Text("First").tag(FolderPlacement.first)
                    Text("Last").tag(FolderPlacement.last)
                    Text("Mixed with apps").tag(FolderPlacement.mixed)
                }
                HStack {
                    if let sortStatus {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                .accessibilityHidden(true)
                            Text(sortStatus)
                        }
                        .font(.caption)
                    }
                    Spacer()
                    Button("Sort Everything…") { confirmSort = true }
                }
                .announcing(sortStatus)
                .task(id: sortStatus) {
                    guard sortStatus != nil else { return }
                    try? await Task.sleep(for: .seconds(4))
                    if !Task.isCancelled { sortStatus = nil }
                }
                Text("Sort Everything re-flows every page and clears page titles. ⌘Z in the grid undoes it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onAppear { rows = grid.rows; columns = grid.columns }
        // Undo, a load or an import can resize the grid while this tab is open.
        .onChange(of: [grid.rows, grid.columns]) { rows = state.grid.rows; columns = state.grid.columns }
        // The grid, where ⌘Z would undo it, is hidden behind Settings: ask first.
        .confirmationDialog("Sort everything by name?", isPresented: $confirmSort) {
            Button("Sort Everything", role: .destructive) {
                state.sortEverything()
                sortStatus = String(localized: "Sorted — ⌘Z in the grid undoes it")
            }
        } message: {
            Text(state.sortEverythingDetail)
        }
        .confirmationDialog("Re-flow the grid?", isPresented: $confirm) {
            Button("Resize to \(rows) × \(columns)") { apply() }
        } message: {
            Text("Items move between pages, and each page takes the title of the page its first item came from. You can undo this from the grid with ⌘Z.")
        }
    }

    func apply() {
        state.resize(rows: rows, columns: columns)
    }
}
