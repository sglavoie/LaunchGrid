#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
    static func menusStep(_ parts: [String], _ arg: String, dir: String, state: AppState, overlay: OverlayController,
        delegate: AppDelegate, strict: Bool) async -> StepResult {
        switch parts[0] {
        case "pages": print("pages(\(state.currentPage)):", state.grid.pages.map { $0.items.prefix(5).map(\.title) + ["#\($0.items.count)"] }); fflush(stdout)
        case "wait": try? await Task.sleep(for: .seconds(Double(arg) ?? 1))
        case "axrequest":
            // "axrequest:secs": turns the Dock's badges on, as the Settings toggle does (which
            // asks macOS for Accessibility), then waits up to secs for it to be allowed.
            state.prefs.showDockBadges = true
            if !DockBadges.permitted { DockBadges.requestAccess() }
            let end = Date().addingTimeInterval(Double(arg) ?? 120)
            while !DockBadges.permitted && Date() < end { try? await Task.sleep(for: .milliseconds(500)) }
            print("axrequest: permitted=\(DockBadges.permitted)"); fflush(stdout)
        case "badgestate":
            print("badgestate: \(state.dockBadges)"); fflush(stdout)
        case "snap": snapshot(name: arg.isEmpty ? "snap" : arg, dir: dir)
        case "dump": print(String(data: (try? GridStore.encode(state.grid)) ?? Data(), encoding: .utf8) ?? "")
        case "titleedit":
            // Opens the rename card for the current page's title, as clicking the title does.
            state.beginPageTitleEdit(state.currentPage)
        case "menuhold":
            // Builds the first item's right-click menu now, for "menurun" to choose from later,
            // as a menu left open while a rescan changes the pages.
            if let first = state.currentItems.first { heldMenu = MenuEntry.item(first, state: state) }
        case "focusmenuhold":
            // The ⌃Return menu of the focused item, in an open folder too, for "menurun".
            let focused = state.focusIndex.flatMap { i in state.openFolder.map { $0.items[safe: i]?.gridItem } ?? state.currentItems[safe: i] }
            if let focused { heldMenu = MenuEntry.item(focused, state: state) }
        case "smenuhold":
            // The first search result's right-click menu, a search-only action's too, for "menurun".
            if let first = state.allSearchResults.first { heldMenu = MenuEntry.item(first.item, state: state) }
        case "cmdheld":
            // As holding ⌘ alone for a moment does: the shortcut strip and number badges.
            state.commandHeld = arg != "off"
        case "menutitles":
            print("menutitles: \(heldMenu.map(\.title).filter { !$0.isEmpty })"); fflush(stdout)
        case "pagemenuhold":
            // Builds the ⋯ menu (the background's right-click menu) for "menurun", as it is
            // over search results or an open folder.
            heldMenu = MenuEntry.page(state: state)
        case "menurun":
            // Chooses the entry titled `arg` (in a submenu too) of the menu "menuhold" built.
            func find(_ entries: [MenuEntry]) -> (@MainActor () -> Void)? {
                for e in entries {
                    switch e.kind {
                    case .action(let run) where e.title == arg: return run
                    case .submenu(let sub): if let run = find(sub) { return run }
                    default: break
                    }
                }
                return nil
            }
            if let run = find(heldMenu) { run() } else {
                print("menurun: no \(arg)"); fflush(stdout)
                if strict { return .abort("No held menu action named '\(arg)'") }
            }
        case "pagetitle":
            // Titles the current page, as the rename card does.
            let p = state.currentPage
            state.apply { $0.setPageTitle(p, arg) }
        case "foldername":
            // Renames the open folder (or the first folder on the page).
            if let id = state.openFolder?.id ?? state.currentItems.first(where: { $0.folder != nil })?.id {
                state.apply { $0.rename(id, to: arg) }
            }
        case "importdb":
            // "importdb:/path/db": imports it as from AppGrid, asking before replacing; async,
            // so the script goes on while the alert is up.
            let url = URL(fileURLWithPath: arg)
            DispatchQueue.main.async { delegate.debugImport(url, from: "AppGrid") }
        case "statusmenu-attach":
            // "on": the menu-bar icon keeps its menu, as while VoiceOver runs.
            delegate.attachesStatusMenu = arg == "on"
            delegate.applyMenuBarIcon()
        case "rescan":
            // A real scan, as Rescan Now does; the script waits for it.
            await withCheckedContinuation { done in state.rescan { done.resume() } }
            print("rescan: \(state.installed.count) apps")
            fflush(stdout)
        case "apps":
            // Every app on the grid whose name contains `arg`, with its path.
            print("apps: \(state.grid.allApps.filter { $0.name.localizedCaseInsensitiveContains(arg) }.map(\.path))")
            fflush(stdout)
        case "missingapps":
            // Add Missing Apps' list, names containing `arg`.
            print("missingapps: \(state.missingApps.map(\.path).filter { arg.isEmpty || $0.localizedCaseInsensitiveContains(arg) })")
            fflush(stdout)
        case "setenv":
            // "setenv:NAME=value" ("NAME=" unsets it), e.g. LAUNCHGRID_DEBUG_LOGIN_STATUS mid-run.
            let kv = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if kv.count == 2 { if kv[1].isEmpty { unsetenv(kv[0]) } else { setenv(kv[0], kv[1], 1) } }
        case "followmove":
            // "followmove:/old/A.app>/new/A.app", as when a bookmark finds a moved app.
            let n = arg.components(separatedBy: ">")
            if n.count == 2 { state.followMovedApps([n[0]: n[1]]) }
        case "motion":
            // Whether Reduce Motion turns the animations off, as the views ask it.
            // "motion:on|off" sets LaunchGrid's own Reduce Motion setting first.
            if arg == "on" || arg == "off" { state.prefs.reduceMotion = arg == "on" }
            print("motion: reduce=\(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) snappy=\(Motion.snappy) drag=\(AppState.dragMotion(.default) != nil) page=\(AppState.pageAnimation != nil)")
            fflush(stdout)
        case "volumes":
            let listed = (try? FileManager.default.contentsOfDirectory(atPath: "/Volumes"))?.sorted()
            print("volumes: \(Volume.mountedNames().map { $0.sorted() } ?? []) listing=\(listed.map { "\($0)" } ?? "denied")")
            fflush(stdout)
        case "savedfile":
            // What is on disk now, not in memory.
            let saved = try? state.store.load()
            print("savedfile: pages=\(saved.map { $0.pages.compactMap(\.title) }.map { "\($0)" } ?? "unreadable") apps=\(saved?.allApps.count ?? 0)")
            fflush(stdout)
        case "quit": NSApp.terminate(nil)
        default: return .unhandled
        }
        return .done
    }
}
#endif
