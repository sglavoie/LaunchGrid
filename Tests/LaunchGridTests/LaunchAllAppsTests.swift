import AppKit
import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// Launch All Apps on a folder: from its menu (right-click and ⌃Return) and ⌥-click.
@MainActor @Suite(.tempDir) struct LaunchAllAppsTests {
    struct Boom: LocalizedError {
        var errorDescription: String? { "It's damaged" }
    }

    /// Records each app opened, with whether it was to come forward; `failing` paths throw.
    @MainActor final class FakeApps {
        var opened: [(path: String, activates: Bool)] = []
        var failing: Set<String> = []

        func install(on state: AppState) {
            state.openApp = { [self] app, activates, _, _, _ in
                opened.append((app.path, activates))
                if failing.contains(app.path) { throw Boom() }
                return (app.path, NSRunningApplication.current)
            }
        }
    }

    func app(_ name: String) -> AppRef {
        AppRef(bundleID: "com.test.\(name)", path: "/Applications/\(name).app", name: name)
    }

    /// A grid holding one folder of `members`, shown, with fakes for apps and actions.
    func state(_ members: [FolderMember], apps: FakeApps, actions: FakeOpener) -> (AppState, Folder) {
        let state = makeState(["Outside"])
        let folder = Folder(name: "Development", items: members)
        state.apply { $0.pages[0].items.append(.folder(folder)) }
        apps.install(on: state)
        actions.install(on: state)
        state.isShown = true
        return (state, folder)
    }

    func waitUntil(_ condition: @MainActor () -> Bool, seconds: Double = 10) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { Issue.record("timed out waiting"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func launchAllEntry(_ folder: Folder, _ state: AppState) -> MenuEntry? {
        MenuEntry.item(.folder(folder), state: state).first { $0.title == "Launch All Apps" }
    }

    @Test func theMenuOpensEveryAppOnceSkipsActionsAndHidesOnce() async throws {
        // More than one of the folder's pages, the same app twice, and an action that opens a file with an app.
        let names = (1...20).map { "App\($0)" }
        let copy = AppRef(bundleID: "com.test.App1", path: "/Applications/App1.app", name: "App1")
        let members = names.map { FolderMember.app(app($0)) } + [
            .app(copy),
            .action(Action(name: "Notes", kind: .openFile(path: "/Users/x/notes.txt", appPath: "/Applications/TextEdit.app"))),
            .action(Action(name: "TextEdit", kind: .openFile(path: "/Applications/TextEdit.app", appPath: nil))),
            .action(Action(name: "Docs", kind: .openURL(template: "https://example.com"))),
        ]
        let apps = FakeApps(), actions = FakeOpener()
        let (state, folder) = state(members, apps: apps, actions: actions)
        var hid = 0, behind = 0
        state.onHideForLaunch = { hid += 1 }
        state.onLaunchedBehind = { _ in behind += 1 }

        let entry = try #require(launchAllEntry(folder, state))
        #expect(entry.enabled)
        guard case .action(let run) = entry.kind else { Issue.record("not a button"); return }
        run()
        try await waitUntil { apps.opened.count == 20 }

        #expect(apps.opened.map(\.path) == names.map { "/Applications/\($0).app" })
        // Only the first comes forward: the focus doesn't pass from app to app.
        #expect(apps.opened.map(\.activates) == [true] + Array(repeating: false, count: 19))
        #expect(actions.opened.isEmpty && actions.openedWith.isEmpty)
        #expect(hid == 1 && behind == 0)
        #expect(state.launchingID == folder.id && state.launchFlight == nil)
        #expect(state.prefs.usage.score(.app(app("App20"))) > 0)
    }

    @Test func optionClickWithTheGridStayingUpOpensThemBehind() async throws {
        let apps = FakeApps(), actions = FakeOpener()
        let (state, folder) = state([.app(app("Editor")), .app(app("Terminal"))], apps: apps, actions: actions)
        state.prefs.hideAfterLaunch = false
        var hid = 0, behind = 0
        state.onHideForLaunch = { hid += 1 }
        state.onLaunchedBehind = { _ in behind += 1 }

        state.activate(.folder(folder), allApps: true)
        try await waitUntil { behind == 1 && apps.opened.count == 2 }
        #expect(apps.opened.map(\.activates) == [false, false])
        #expect(hid == 0)
        #expect(state.launchPulse.id == folder.id && state.launchingID == nil)
        #expect(state.openFolderID == nil)

        // A plain click still opens the folder.
        state.activate(.folder(folder))
        #expect(state.openFolderID == folder.id && apps.opened.count == 2)
    }

    @Test func aFolderOfActionsOnlyDisablesTheCommandAndOptionClickOpensIt() throws {
        let apps = FakeApps(), actions = FakeOpener()
        let file = Action(name: "TextEdit", kind: .openFile(path: "/Applications/TextEdit.app", appPath: nil))
        let (state, folder) = state([.action(file)], apps: apps, actions: actions)
        var hid = 0
        state.onHideForLaunch = { hid += 1 }

        #expect(try #require(launchAllEntry(folder, state)).enabled == false)
        #expect(state.launchAllApps(inFolder: folder.id) == nil)
        state.activate(.folder(folder), allApps: true)
        #expect(state.openFolderID == folder.id)
        #expect(apps.opened.isEmpty && actions.opened.isEmpty && hid == 0)
    }

    @Test func oneFailureDoesNotStopTheOthersAndIsToldInAToast() async throws {
        let apps = FakeApps(), actions = FakeOpener()
        apps.failing = ["/Applications/DB.app"]
        let (state, folder) = state([.app(app("Editor")), .app(app("DB")), .app(app("Terminal"))], apps: apps, actions: actions)
        state.prefs.hideAfterLaunch = false

        await state.launchAllApps(inFolder: folder.id)?.value
        #expect(apps.opened.map(\.path) == ["/Applications/Editor.app", "/Applications/DB.app", "/Applications/Terminal.app"])
        #expect(state.toast == "Could not open DB: It's damaged")
        #expect(!state.launchingApps.contains(folder.items[1].id))
    }

    @Test func failuresOnceHiddenAreOneAlert() async throws {
        let apps = FakeApps(), actions = FakeOpener()
        apps.failing = ["/Applications/DB.app", "/Applications/Terminal.app"]
        let (state, folder) = state([.app(app("Editor")), .app(app("DB")), .app(app("Terminal"))], apps: apps, actions: actions)
        var errors: [String] = []
        state.onError = { title, detail in errors.append("\(title) | \(detail)") }
        state.onHideForLaunch = { state.isShown = false }

        await state.launchAllApps(inFolder: folder.id)?.value
        #expect(apps.opened.count == 3)
        #expect(errors == ["Could not open DB and Terminal | DB: It's damaged\nTerminal: It's damaged"])
        #expect(state.toast == nil)
    }
}
