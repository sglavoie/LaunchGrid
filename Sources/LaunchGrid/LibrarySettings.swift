import AppKit
import Carbon.HIToolbox
import SwiftUI
import LaunchGridCore

/// Every action, search-only ones too (the only place besides search to reach those), with
/// what can be done to each. Each change is one step ⌘Z in the grid undoes.
#if !APP_STORE

/// The terminal app commands set to run in a terminal open in: Terminal, or iTerm or Ghostty
/// when installed, or any app chosen with Browse.
struct TerminalPicker: View {
    @Environment(AppState.self) private var state

    /// The well-known terminals installed here, by path.
    var known: [(name: String, path: String)] {
        [("com.googlecode.iterm2", "iTerm"), ("com.mitchellh.ghostty", "Ghostty")].compactMap { id, name in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { (name, $0.path) }
        }
    }

    var body: some View {
        let prefs = state.prefs
        let chosen = prefs.terminalAppPath ?? ""
        let options = known
        Picker("Open commands in", selection: Binding(get: { chosen }, set: { path in
            if path == "browse" { browse() } else { prefs.terminalAppPath = path.isEmpty ? nil : path }
        })) {
            Text("Terminal").tag("")
            ForEach(options, id: \.path) { Text($0.name).tag($0.path) }
            if !chosen.isEmpty && !options.contains(where: { $0.path == chosen }) {
                Text(FileManager.default.displayName(atPath: chosen)).tag(chosen)
            }
            Divider()
            Text("Browse…").tag("browse")
        }
        Text("Commands and scripts set to run in a terminal open in this app.")
            .font(.caption).foregroundStyle(.secondary)
    }

    func browse() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { state.prefs.terminalAppPath = url.path }
    }
}

#endif

struct ActionsSection: View {
    @Environment(AppState.self) private var state

    var body: some View {
        Section("Actions") {
            let actions = state.grid.allActions
            if actions.isEmpty {
                Text("Actions open links, files and Shortcuts from the grid and from search.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(actions) { action in
                HStack(spacing: 8) {
                    ActionTile(action: action, size: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(action.name).lineLimit(1)
                        let detail = action.keywords.isEmpty ? nil : action.keywords.joined(separator: ", ")
                        if let detail { Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer()
                    Toggle("Show on grid", isOn: Binding(get: { action.showsOnGrid },
                                                         set: { state.setShowsOnGrid(action.id, $0) }))
                        .toggleStyle(.checkbox)
                        .accessibilityLabel(Text("Show \(action.name) on grid"))
                    Button("Edit…") { state.editAction(action.id) }
                        .accessibilityLabel(Text("Edit \(action.name)"))
                    Button(role: .destructive) {
                        state.remove([action.id])
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                    .help("Remove this action")
                    .accessibilityLabel(Text("Remove \(action.name)"))
                }
            }
            Button("New Action…") { state.newAction() }
            if !actions.isEmpty {
                Text("Removing an action or changing where it shows can be undone from the grid with ⌘Z.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct LibrarySettings: View {
    @Environment(AppState.self) private var state
    let actions: LibraryActions
    @State var confirmRebuild: BuildStyle?
    /// Feedback for Rescan Now and Regenerate Icons.
    @State var libraryStatus: String?
    /// While one of them runs, its status stays until it calls back.
    @State var libraryBusy = false
    /// The grid file last saved from here, to confirm it and show it in Finder.
    @State var savedFile: URL?
    /// What the last load or import from here brought in.
    @State var importStatus: String?

    var body: some View {
        @Bindable var prefs = state.prefs
        Form {
            Section("Apps") {
                LabeledContent("On the grid") { Text("\(state.grid.allApps.count) apps, \(state.grid.pages.count) pages") }
                LabeledContent("Installed") { Text("\(state.installed.count) apps found") }
                LabeledContent("Excluded") { Text("\(state.excludedApps.count) apps") }
                HStack {
                    Button("Choose Apps…") { actions.chooseApps() }
                    Button("Add Missing Apps…") { actions.addMissing() }
                }
                HStack {
                    Button("Rescan Now") {
                        (libraryBusy, libraryStatus) = (true, String(localized: "Rescanning…"))
                        state.rescan { (libraryBusy, libraryStatus) = (false, String(localized: "Found \(state.installed.count) apps")) }
                    }
                    Button("Regenerate Icons") {
                        (libraryBusy, libraryStatus) = (true, String(localized: "Regenerating icons…"))
                        state.regenerateIcons { (libraryBusy, libraryStatus) = (false, String(localized: "Icons regenerated")) }
                    }
                    if let libraryStatus {
                        Text(libraryStatus).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .announcing(libraryStatus)
                .task(id: libraryStatus) {
                    // A result stays a few seconds; work in progress until it calls back.
                    guard libraryStatus != nil, !libraryBusy else { return }
                    try? await Task.sleep(for: .seconds(4))
                    if !Task.isCancelled { libraryStatus = nil }
                }
                Text("Excluded apps stay off the grid and aren't added back by scans or rebuilds.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Spring Cleaning") {
                Picker("Offer what's unused for", selection: $prefs.cleaningPeriod) {
                    ForEach(SpringCleaning.Period.allCases) { Text($0.label).tag($0) }
                }
                Toggle("Fade unused apps on the grid", isOn: $prefs.fadeUnused)
                LabeledContent("Unused for \(prefs.cleaningPeriod.duration)") {
                    HStack {
                        Text("\(state.cleaningCandidates.count) items")
                        Button("Spring Cleaning…") { actions.showSpringCleaning() }
                    }
                }
                if !prefs.keptFromCleaning.isEmpty {
                    LabeledContent("Kept") {
                        HStack {
                            Text("\(prefs.keptFromCleaning.count) items")
                            Button("Offer Again") { prefs.keptFromCleaning = [] }
                        }
                    }
                }
                Text("Apps and actions slowly lose their colour once they've gone unused for half that time. A use is an open from LaunchGrid, or an app seen running however it was opened, noted since \(prefs.lastUseSince.formatted(date: .abbreviated, time: .omitted)). Nothing is read from your disk.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ActionsSection()
            Section("Rebuild") {
                HStack {
                    Button("Rebuild by Category…") { confirmRebuild = .byCategory }
                    Button("Rebuild Alphabetically…") { confirmRebuild = .alphabetical }
                    Button("Rebuild by Colour…") { confirmRebuild = .byColour }
                }
                .disabled(!state.hasScanned)
                Text(state.hasScanned ? "Lays out every installed app that isn't excluded from scratch, the same as the choices on the welcome screen."
                     : "Looking for installed apps…")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Extra folders to scan") {
                let unreadable = state.unreadableFolders, missing = state.missingFolders
                ForEach(prefs.extraFolders, id: \.self) { path in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(path).lineLimit(1).truncationMode(.middle)
                            if missing.contains(path) {
                                WarningCaption(Text("Not found. Its apps stay on the grid until it's back."))
                            } else if unreadable.contains(path) {
                                WarningCaption(Text("LaunchGrid couldn't read this folder. Check its permissions in Privacy & Security, or remove it and add it again."))
                            }
                        }
                        Spacer()
                        Button(role: .destructive) {
                            prefs.extraFolders.removeAll { $0 == path }
                            FileAccess.releaseSetting(path, prefs: prefs)
                            actions.foldersChanged()
                        } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Remove this folder")
                        .accessibilityLabel(Text("Remove \((path as NSString).lastPathComponent)"))
                        .accessibilityHint(Text(path))
                    }
                }
                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url, !prefs.extraFolders.contains(url.path) {
                        if PickedFileAccess.addFolder(url, prefs: prefs) { actions.foldersChanged() }
                    }
                }
                // Folders inside the scan folders, or the standard ones, that couldn't be read.
                let others = unreadable.filter { !prefs.extraFolders.contains($0) }
                if !others.isEmpty {
                    WarningCaption(Text("Couldn't be read, so new apps there won't appear: \(others.map { ($0 as NSString).abbreviatingWithTildeInPath }.formatted(.list(type: .and)))"))
                }
            }
            Section("Grid file") {
                HStack {
                    Button("Save Grid File…") { actions.saveFile { savedFile = $0 } }
                    Button("Load Grid File…") { actions.loadFile { importStatus = $0 } }
                }
                if let savedFile {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text("Saved \(savedFile.lastPathComponent)").lineLimit(1).truncationMode(.middle)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([savedFile]) }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                    .announcing(String(localized: "Saved \(savedFile.lastPathComponent)"))
                }
                let (appGrid, launchpad) = (LaunchpadImporter.appGridDatabaseURL != nil, LaunchpadImporter.launchpadDatabaseURL != nil)
                HStack {
                    Button("Import from AppGrid…") { actions.importAppGrid { importStatus = $0 } }
                        .disabled(!appGrid)
                    Button("Import from Launchpad…") { actions.importLaunchpad { importStatus = $0 } }
                        .disabled(!launchpad)
                }
                // Why a button is dimmed: macOS 26 no longer keeps Launchpad's layout.
                switch (appGrid, launchpad) {
                case (false, false): Text("No AppGrid or Launchpad layout was found on this Mac; macOS 26 no longer keeps Launchpad’s.").font(.caption).foregroundStyle(.secondary)
                case (false, true): Text("No AppGrid layout was found on this Mac.").font(.caption).foregroundStyle(.secondary)
                case (true, false): Text("No Launchpad layout was found on this Mac; macOS 26 no longer keeps one.").font(.caption).foregroundStyle(.secondary)
                case (true, true): EmptyView()
                }
                if let importStatus {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(importStatus)
                    }
                    .font(.caption)
                    .announcing(importStatus)
                }
                Button("Show Data Folder in Finder") { state.showDataFolder() }
                Text("Loading or importing replaces the current layout; ⌘Z in the grid undoes it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("Rebuild the grid from scratch?", isPresented: Binding(
            get: { confirmRebuild != nil }, set: { if !$0 { confirmRebuild = nil } }
        ), presenting: confirmRebuild) { style in
            Button("Rebuild", role: .destructive) { actions.rebuild(style) }
        } message: { _ in
            Text("Folders, page titles and your custom order will be replaced. You can undo this from the grid with ⌘Z.")
        }
    }
}

struct LibraryActionsKey: EnvironmentKey {
    static let defaultValue: LibraryActions? = nil
}

extension EnvironmentValues {
    var libraryActions: LibraryActions? {
        get { self[LibraryActionsKey.self] }
        set { self[LibraryActionsKey.self] = newValue }
    }
}
