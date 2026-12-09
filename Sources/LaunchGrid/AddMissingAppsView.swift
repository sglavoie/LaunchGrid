import AppKit
import Carbon.HIToolbox
import SwiftUI
import LaunchGridCore

// MARK: - Add missing apps

struct AddMissingAppsView: View {
    @Environment(AppState.self) private var state
    var close: () -> Void
    @State var chosen: Set<String> = []
    @State var filter = ""

    var body: some View {
        let all = state.missingApps
        let missing = all.filter { filter.isEmpty || Search.score($0.name, query: filter) != nil }
        // Picks survive filtering; apps that stopped being missing (e.g. a rescan) don't count.
        let picked = all.filter { chosen.contains($0.path) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Missing Apps").font(.title2.weight(.semibold))
            Text("Installed apps that are not on the grid, including ones you removed.")
                .foregroundStyle(.secondary)
            TextField("Filter", text: $filter).textFieldStyle(.roundedBorder)
            List(missing, id: \.path) { app in
                Toggle(isOn: Binding(
                    get: { chosen.contains(app.path) },
                    set: { if $0 { chosen.insert(app.path) } else { chosen.remove(app.path) } }
                )) {
                    HStack {
                        AppIcon(path: app.path, size: 24)
                        Text(app.name)
                        Spacer()
                        Text(app.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                }
            }
            .frame(minHeight: 280)
            .overlay {
                Group {
                    if state.installed.isEmpty { Text("Looking for installed apps…") }
                    else if all.isEmpty { Text("Every installed app is on the grid.") }
                    else if missing.isEmpty { Text("No missing apps match “\(filter)”.") }
                }
                .foregroundStyle(.secondary)
            }
            HStack {
                Button("Select All") { chosen.formUnion(missing.map(\.path)) }.disabled(missing.isEmpty)
                Button("Browse for App…") { browse(adding: picked) }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Add \(picked.count)") {
                    state.addApps(picked)
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(20)
        // The window can grow, to show more of each path.
        .frame(minWidth: 560, minHeight: 520)
    }

    /// Adds apps from anywhere on disk, along with those already ticked in the list.
    func browse(adding picked: [InstalledApp]) {
        let browsed = AppBrowser.pick(scannedPaths: Set(state.installed.map(\.path)))
        guard !browsed.isEmpty else { return }
        let apps = picked + browsed.filter { app in !picked.contains { $0.path == app.path } }
        state.addApps(apps)
        close()
    }
}

/// The open panel for apps from anywhere on disk ("Browse for App…").
@MainActor
enum AppBrowser {
    /// The apps picked, remembered (in the sandbox) so access to them outlasts this run.
    static func pick(scannedPaths: Set<String> = []) -> [InstalledApp] {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        guard panel.runModal() == .OK else { return [] }
        let browsed = panel.urls.compactMap { AppScanner.read(appAt: $0) }
        // Apps outside the scan folders are read again at each scan.
        return PickedFileAccess.appsWithLastingAccess(browsed, scannedPaths: scannedPaths)
    }
}

/// Commits panel choices only when their sandbox access will survive this run. A bookmark
/// made but not yet open is kept for folders and apps, so the next restore can retry it.
@MainActor
enum PickedFileAccess {
    static func replaceImage(with url: URL, prefs: Preferences) -> Bool {
        let old = prefs.customImagePath
        guard FileAccess.remember(url) else {
            // Keep showing the working image. An unopened new bookmark has no selected
            // setting to retry for, so leave no unused bookmark behind either.
            if old != url.path { FileAccess.releaseSetting(url.path, prefs: prefs) }
            return false
        }
        prefs.customImagePath = url.path
        // An action may still use the old picture: it keeps its bookmark until none does.
        if let old, old != url.path { FileAccess.releaseSetting(old, prefs: prefs) }
        return true
    }

    static func addFolder(_ url: URL, prefs: Preferences) -> Bool {
        guard !prefs.extraFolders.contains(url.path), FileAccess.rememberForSelection(url) else { return false }
        prefs.extraFolders.append(url.path)
        return true
    }

    static func appsWithLastingAccess(_ apps: [InstalledApp], scannedPaths: Set<String> = []) -> [InstalledApp] {
        // An app already found by the scanner has lasting access through its scan root.
        apps.filter { scannedPaths.contains($0.path) || FileAccess.rememberForSelection(URL(fileURLWithPath: $0.path)) }
    }
}

// MARK: - Choose apps

/// Includes or excludes apps in bulk. Changes are kept as overrides of what the grid holds,
/// so a rescan while the window is open doesn't turn into unintended exclusions.
struct ChooseAppsView: View {
    @Environment(AppState.self) private var state
    var close: () -> Void
    @State var changes: [String: Bool] = [:]
    @State var filter = ""

    var body: some View {
        let all = state.selectableApps
        let initial = state.includedPaths
        let shown = all.filter { filter.isEmpty || Search.score($0.name, query: filter) != nil }
        let isOn = { (app: InstalledApp) in changes[app.path] ?? initial.contains(app.path) }
        let include = all.filter { changes[$0.path] == true && !initial.contains($0.path) }
        let exclude = all.filter { changes[$0.path] == false && initial.contains($0.path) }
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose Apps").font(.title2.weight(.semibold))
            Text(state.hasGridFile
                 ? "Unchecked apps leave the grid and aren't added back by scans or rebuilds."
                 : "Unchecked apps are left out of your grid and aren't added later by scans. You can change this in Settings › Library.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Filter", text: $filter).textFieldStyle(.roundedBorder)
            List(shown, id: \.path) { app in
                Toggle(isOn: Binding(get: { isOn(app) }, set: { changes[app.path] = $0 })) {
                    HStack {
                        AppIcon(path: app.path, size: 24)
                        Text(app.name)
                        Spacer()
                        Text(app.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    }
                }
            }
            .frame(minHeight: 280)
            .overlay {
                Group {
                    if all.isEmpty { Text("Looking for installed apps…") }
                    else if shown.isEmpty { Text("No apps match “\(filter)”.") }
                }
                .foregroundStyle(.secondary)
            }
            HStack {
                Button("Include All") { for app in shown { changes[app.path] = true } }.disabled(shown.isEmpty)
                Button("Exclude All") { for app in shown { changes[app.path] = false } }.disabled(shown.isEmpty)
                Text("\(all.filter(isOn).count) of \(all.count) included")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Apply") {
                    state.chooseApps(include: include, exclude: exclude)
                    close()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(include.isEmpty && exclude.isEmpty)
            }
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 520)
    }
}
