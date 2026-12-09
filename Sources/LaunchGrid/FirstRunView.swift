import AppKit
import Carbon.HIToolbox
import SwiftUI
import LaunchGridCore

// MARK: - First run

struct FirstRunView: View {
    @Environment(AppState.self) private var state
    let actions: LibraryActions
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 56, height: 56)
                VStack(alignment: .leading) {
                    Text("Welcome to LaunchGrid").font(.title.weight(.semibold))
                    Text("Choose how to set up your grid. You can change it later in Settings › Library.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let problem = state.loadProblem {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(problem.message)
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([problem.backup]) }
                            .buttonStyle(.link)
                    }
                }
                .padding(12)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            }
            appsChoice
            option("Build by category", "One page per kind of app — Productivity, Developer Tools, Creativity…",
                   "square.grid.3x3.square", requiresScan: true) { actions.rebuild(.byCategory) }
            option("Build alphabetically", "All apps in name order.", "textformat.abc", requiresScan: true) {
                actions.rebuild(.alphabetical)
            }
            option("Build by colour", "Every icon by its colour, red through purple: a rainbow across the pages.",
                   "paintpalette", requiresScan: true) { actions.rebuild(.byColour) }
            if LaunchpadImporter.appGridDatabaseURL != nil {
                option("Import from AppGrid", "Bring over your AppGrid pages and folders.", "square.and.arrow.down") {
                    actions.importAppGrid(nil)
                }
            }
            if LaunchpadImporter.launchpadDatabaseURL != nil {
                option("Import from Launchpad", "Use the layout of the old macOS Launchpad.", "square.and.arrow.down.on.square") {
                    actions.importLaunchpad(nil)
                }
            }
            option("Load a grid file…", "A file saved from LaunchGrid, or an AppGrid .agrid file.", "doc") { actions.loadFile(nil) }
            Divider()
            // Only the icons that are on (the Dock icon is off by default), and the shortcut
            // only when one is registered: it may be off, or taken by another app.
            let shortcut = HotkeyService.shared.activeCombo.map { KeyCombo.describe(keyCode: $0.keyCode, modifiers: $0.modifiers) }
            Group {
                switch (state.prefs.showInMenuBar, state.prefs.showInDock, shortcut) {
                case (true, true, let shortcut?): Text("Open LaunchGrid with **\(shortcut)**, the menu bar icon, or the Dock icon.")
                case (false, true, let shortcut?): Text("Open LaunchGrid with **\(shortcut)** or the Dock icon.")
                case (_, _, let shortcut?): Text("Open LaunchGrid with **\(shortcut)** or the menu bar icon.")
                case (true, true, nil): Text("Open LaunchGrid with the menu bar icon or the Dock icon.")
                case (false, true, nil): Text("Open LaunchGrid with the Dock icon.")
                case (_, _, nil): Text("Open LaunchGrid with the menu bar icon.")
                }
            }
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 520)
    }

    /// Which apps the build (or an import's new-app scan) brings in.
    var appsChoice: some View {
        let total = state.selectableApps.count
        let included = state.includedPaths.count
        return HStack(spacing: 12) {
            Image(systemName: "checklist").font(.title2).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text("Apps to include").font(.headline)
                Text(total == 0 ? "Looking for installed apps…"
                     : included == total ? "All \(total) installed apps." : "\(included) of \(total) installed apps.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Choose…") { actions.chooseApps() }
                .disabled(state.installed.isEmpty)
        }
        .padding(12)
    }

    /// - Parameter requiresScan: unavailable until the first scan has found the installed apps.
    func option(_ title: LocalizedStringKey, _ detail: LocalizedStringKey, _ icon: String, requiresScan: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button {
            action()
            if state.hasGridFile { close() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title2).frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.headline)
                    Text(detail).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            .padding(12)
            .contentShape(Rectangle())
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(requiresScan && (!state.hasScanned || state.installed.isEmpty))
    }
}

extension View {
    /// Reads `message` out to VoiceOver whenever it appears or changes, as the grid's toasts are.
    func announcing(_ message: String?) -> some View {
        onChange(of: message, initial: true) { _, message in
            if let message { AccessibilityNotification.Announcement(message).post() }
        }
    }
}

#if !APP_STORE

/// The Dock badges toggle, with what macOS still has to allow.
struct DockBadgesSetting: View {
    @Bindable var prefs: Preferences
    @State var permitted = DockBadges.permitted

    var body: some View {
        Toggle("Show the Dock’s badges on icons", isOn: $prefs.showDockBadges)
            .onChange(of: prefs.showDockBadges) { _, on in
                if on && !DockBadges.permitted { DockBadges.requestAccess() }
            }
        Text("Unread mail, messages and other counts apps show on the Dock, on their tiles too, and added up on a folder. LaunchGrid reads them from the Dock while the grid is up, through Accessibility, and keeps nothing.")
            .font(.caption).foregroundStyle(.secondary)
        if prefs.showDockBadges && !permitted {
            Text("macOS hasn’t allowed it yet: turn LaunchGrid on under Privacy & Security › Accessibility.")
                .font(.caption).foregroundStyle(.orange)
            Button("Open Accessibility Settings…") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
        }
        // Granted in System Settings while this is open: the warning goes once it's allowed.
        Color.clear.frame(height: 0)
            .task(id: prefs.showDockBadges) {
                while !Task.isCancelled {
                    permitted = DockBadges.permitted
                    if permitted || !prefs.showDockBadges { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
    }
}

#endif
