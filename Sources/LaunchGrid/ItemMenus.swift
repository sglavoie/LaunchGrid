import AppKit
import SwiftUI
import LaunchGridCore

// MARK: - Menus

/// One line of a grid menu. The menus are described once, so a right-click (SwiftUI) and
/// ⌃Return (AppKit, which macOS 14 can't host SwiftUI menus in) show the same thing.
struct MenuEntry {
    enum Kind {
        case action(@MainActor () -> Void)
        case submenu([MenuEntry])
        case divider
    }

    var title = ""
    var kind: Kind
    var enabled = true
    var destructive = false
    /// The key that does the same from the grid, shown beside the title (`MenuKey`).
    var key: MenuKey?

    /// How many item menus were built, for the debug scripts.
    nonisolated(unsafe) static var builds = 0

    static var divider: MenuEntry { MenuEntry(kind: .divider) }

    static func button(_ title: String, enabled: Bool = true, destructive: Bool = false, key: MenuKey? = nil,
                       _ action: @escaping @MainActor () -> Void) -> MenuEntry {
        MenuEntry(title: title, kind: .action(action), enabled: enabled, destructive: destructive, key: key)
    }

    static func submenu(_ title: String, _ entries: [MenuEntry]) -> MenuEntry {
        MenuEntry(title: title, kind: .submenu(entries))
    }

    /// The right-click item menu for `item`.
    @MainActor
    static func item(_ item: GridItem, state: AppState) -> [MenuEntry] {
        builds += 1
        // A System Settings pane or a LaunchGrid command found by search is in no layout: it
        // can only be opened.
        if case .action(let a) = item, SettingsPane.pane(for: a.id) != nil || AppCommand.command(for: a.id) != nil {
            return [.button(String(localized: "Open")) { state.activateResult(Search.Match(item: item)) }]
        }
        let targets = state.targets(for: item.id)
        let multi = targets.count > 1
        var entries: [MenuEntry] = []
        if case .app(let a) = item {
            entries.append(.button(String(localized: "Open")) {
                guard let current = state.grid.item(a.id)?.app else { return }
                state.launch(current)
            })
            // What it opened lately, as its Dock menu lists them.
            let recents = multi ? [] : state.recentDocuments(of: a)
            if !recents.isEmpty {
                entries.append(.submenu(String(localized: "Open Recent"), recents.map { url in
                    .button(FileManager.default.displayName(atPath: url.path)) {
                        guard let current = state.grid.item(a.id)?.app else { return }
                        state.openRecent(url, with: current)
                    }
                }))
            }
            entries.append(.button(String(localized: "Show in Finder"), key: .showInFinder) {
                guard let current = state.grid.item(a.id) else { return }
                state.showInFinder(current)
            })
            entries.append(.button(String(localized: "Quick Look"), key: .quickLook) {
                guard let current = state.grid.item(a.id), let url = state.fileURL(of: current) else { return }
                state.onQuickLook(url)
            })
            if !multi && state.isRunning(a) {
                entries.append(.divider)
                entries.append(.button(String(localized: "Hide")) {
                    guard let current = state.grid.item(a.id)?.app else { return }
                    state.command(.hide, current)
                })
                // ⌘⌫ quits the focused app outside edit mode and with nothing selected.
                let quitKey: MenuKey? = !state.editing && state.selection.isEmpty ? .quitApp : nil
                entries.append(.button(String(localized: "Quit"), key: quitKey) {
                    guard let current = state.grid.item(a.id)?.app else { return }
                    state.command(.quit, current)
                })
                entries.append(.button(String(localized: "Force Quit"), destructive: true) {
                    guard let current = state.grid.item(a.id)?.app else { return }
                    state.command(.forceQuit, current)
                })
            }
        } else if case .action(let a) = item {
            entries.append(.button(String(localized: "Open")) {
                guard let current = state.grid.item(a.id)?.action else { return }
                state.run(current, argument: nil)
            })
            if case .openFile = a.kind {
                entries.append(.button(String(localized: "Show in Finder"), key: .showInFinder) {
                    guard let current = state.grid.item(a.id) else { return }
                    state.showInFinder(current)
                })
                entries.append(.button(String(localized: "Quick Look"), key: .quickLook) {
                    guard let current = state.grid.item(a.id), let url = state.fileURL(of: current) else { return }
                    state.onQuickLook(url)
                })
            }
            if let running = state.runningActions[a.id], running.canStop {
                entries.append(.button(String(localized: "Stop")) { state.stopRuns(of: a.id) })
            }
            if state.lastRun[a.id] != nil {
                entries.append(.button(String(localized: "Show Last Output…")) {
                    guard let current = state.grid.item(a.id)?.action else { return }
                    state.onShowLastOutput(current)
                })
            }
            if !multi {
                entries.append(.button(String(localized: "Edit Action…"), key: .editAction) { state.editAction(a.id) })
            }
        } else if case .folder(let f) = item {
            entries.append(.button(String(localized: "Open Folder")) { state.openFolder(f.id) })
            entries.append(.button(String(localized: "Launch All Apps"), enabled: !f.apps.isEmpty) {
                state.launchAllApps(inFolder: f.id)
            })
            entries.append(.button(String(localized: "Ungroup")) { state.apply { $0.ungroup(f.id) } })
        }
        if !multi {
            entries.append(.button(String(localized: "Rename…")) { state.beginRename(item.id) })
        }
        entries.append(.divider)
        // A search-only action is on no page, so there's nothing to move.
        if targets.contains(where: { state.grid.locate($0) != nil }) {
            let pages = state.grid.pages.enumerated().map { p, page in
                MenuEntry.button(page.title.map { String(localized: "\(p + 1) — \($0)", comment: "Move to Page: a page's number and title") } ?? String(localized: "Page \(p + 1)")) {
                    state.moveToPage(targets, pageID: page.id)
                }
            }
            let newPage = MenuEntry.button(String(localized: "New Page")) { state.moveToPage(targets, pageID: nil) }
            entries.append(.submenu(multi ? String(localized: "Move \(targets.count) Items to Page") : String(localized: "Move to Page"),
                                    pages + [.divider, newPage]))
        }
        // Actions don't go in folders yet.
        if multi && state.canGroup(targets) {
            entries.append(.button(String(localized: "Group \(targets.count) Items"), key: state.selection.contains(item.id) ? .group : nil) {
                state.groupSelection(anchor: item.id)
            })
        }
        // Not from search results: the selection would stay behind, out of sight, once the
        // search is cleared (as ⌘A leaves search results alone).
        if state.query.isEmpty {
            let selected = state.selection.contains(item.id)
            entries.append(.button(selected ? String(localized: "Deselect") : String(localized: "Select"), key: .select) { state.toggleSelection(item.id) })
        }
        entries.append(.divider)
        // ⌫ removes the selection, or in edit mode the focused item.
        let removeKey: MenuKey? = multi || state.editing ? .remove : nil
        entries.append(.button(multi ? String(localized: "Remove \(targets.count) Items") : String(localized: "Remove from Grid"),
                               destructive: true, key: removeKey) { state.remove(targets) })
        return entries
    }

    /// The page menu: the ⋯ button's, and a right-click on the background.
    @MainActor
    static func page(state: AppState) -> [MenuEntry] {
        let pageID = state.grid.pages[safe: state.currentPage]?.id
        var entries: [MenuEntry] = [
            .button(state.editing ? String(localized: "Done Editing") : String(localized: "Edit Layout"), key: .edit) { state.editing.toggle() },
            .divider,
            .button(String(localized: "Undo"), enabled: state.canUndo, key: .undo) { state.undo() },
            .button(String(localized: "Redo"), enabled: state.canRedo, key: .redo) { state.redo() },
            .divider,
            .button(String(localized: "New Page"), key: .newPage) { state.newPage() },
            .button(String(localized: "Edit Page Title…")) { if let pageID { state.beginPageTitleEdit(pageID) } },
            .button(String(localized: "New Action…")) { state.newAction(onPage: pageID) },
        ]
        if state.currentItems.isEmpty && state.grid.pages.count > 1 {
            entries.append(.button(String(localized: "Delete Empty Page")) { if let pageID { state.deleteEmptyPage(pageID) } })
        }
        entries += [
            .button(String(localized: "Sort This Page")) { if let pageID { state.sortPage(pageID) } },
            .button(String(localized: "Sort Everything")) { state.sortEverything() },
            .button(String(localized: "Sort Everything by Colour")) { state.sortEverythingByColour() },
            .divider,
            .button(String(localized: "Add Missing Apps…")) { state.onAddMissing() },
            .button(String(localized: "Spring Cleaning…")) { state.showSpringCleaning() },
            .divider,
            .button(String(localized: "Keyboard Shortcuts"), key: .shortcuts) { state.showingShortcuts = true },
            .button(String(localized: "Show Me Around")) { state.startTour() },
            .button(String(localized: "Settings…"), key: .settings) { state.onOpenSettings() },
        ]
        return entries
    }

    /// The same entries as an AppKit menu.
    @MainActor
    static func nsMenu(_ entries: [MenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            switch entry.kind {
            case .divider:
                menu.addItem(.separator())
            case .submenu(let sub):
                let item = NSMenuItem(title: entry.title, action: nil, keyEquivalent: "")
                item.submenu = nsMenu(sub)
                menu.addItem(item)
            case .action(let action):
                let item = ActionMenuItem(title: entry.title, action: action)
                item.isEnabled = entry.enabled
                if let key = entry.key {
                    item.keyEquivalent = key.key
                    item.keyEquivalentModifierMask = key.modifiers
                }
                if entry.destructive {
                    // In red, as the right-click menu shows a destructive button.
                    item.attributedTitle = NSAttributedString(string: entry.title, attributes: [
                        .font: NSFont.menuFont(ofSize: 0), .foregroundColor: NSColor.systemRed,
                    ])
                }
                menu.addItem(item)
            }
        }
        return menu
    }
}

/// An AppKit menu item that runs a closure.
@MainActor
final class ActionMenuItem: NSMenuItem {
    let run: @MainActor () -> Void

    init(title: String, action run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(runAction), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc func runAction() { run() }
}

/// Menu entries as SwiftUI menu content.
struct MenuEntries: View {
    let entries: [MenuEntry]

    var body: some View {
        // By position, so a menu built again unchanged keeps its identity.
        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
            switch entry.kind {
            case .divider:
                Divider()
            case .submenu(let sub):
                Menu(entry.title) { MenuEntries(entries: sub) }
            case .action(let action):
                Button(entry.title, role: entry.destructive ? .destructive : nil) { action() }
                    .disabled(!entry.enabled)
                    .keyboardShortcut(entry.key?.swiftUI)
            }
        }
    }
}

struct ItemMenu: View {
    @Environment(AppState.self) var state
    let item: GridItem

    var body: some View { MenuEntries(entries: MenuEntry.item(item, state: state)) }
}

struct BackgroundMenu: View {
    @Environment(AppState.self) var state

    var body: some View { MenuEntries(entries: MenuEntry.page(state: state)) }
}

/// A command or script's state on its tile: a spinner while it runs, a warning after a
/// failed run, a slash when it can't run here. Said in the tile's accessibility value instead.
struct RunBadge: View {
    enum Status { case running, needsReview, failed, unavailable }

    @Environment(\.colorSchemeContrast) var contrast
    let status: Status?
    let size: CGFloat

    var body: some View {
        if let status {
            let side = min(22, max(12, size * 0.32))
            ZStack {
                Circle().fill(.black.opacity(contrast == .increased ? 0.9 : 0.6))
                switch status {
                case .running:
                    ProgressView().controlSize(.small).scaleEffect(side / 22).tint(.white)
                case .needsReview:
                    Image(systemName: "eye").font(.system(size: side * 0.5, weight: .bold)).foregroundStyle(.yellow)
                case .failed:
                    Image(systemName: "exclamationmark").font(.system(size: side * 0.55, weight: .heavy)).foregroundStyle(.orange)
                case .unavailable:
                    Image(systemName: "nosign").font(.system(size: side * 0.55, weight: .bold)).foregroundStyle(.white)
                }
            }
            .frame(width: side, height: side)
            .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 1))
            .offset(x: -size * 0.04, y: -size * 0.04)
            .accessibilityHidden(true)
        }
    }
}
