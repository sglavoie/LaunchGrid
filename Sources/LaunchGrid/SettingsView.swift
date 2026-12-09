import AppKit
import Carbon.HIToolbox
import SwiftUI
import LaunchGridCore

struct SettingsView: View {
    @Environment(AppState.self) private var state
    let actions: LibraryActions

    var body: some View {
        @Bindable var state = state
        TabView(selection: $state.settingsTab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("General")
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintbrush") }.tag("Appearance")
            LayoutSettings().tabItem { Label("Layout", systemImage: "square.grid.3x3") }.tag("Layout")
            LibrarySettings(actions: actions).tabItem { Label("Library", systemImage: "books.vertical") }.tag("Library")
        }
        .frame(width: 580, height: state.settingsHeight ?? Self.height(for: state.settingsTab))
    }

    /// Tall enough to show the tab without scrolling (as on the website's screenshots), where
    /// the screen has room.
    static func height(for tab: String) -> CGFloat {
        let fits: CGFloat = switch tab {
        case "General": 620
        case "Library": 780
        default: 600
        }
        let room = (screen?.visibleFrame.height ?? 900) - 80
        return max(420, min(fits, room))
    }

    /// The display Settings is on, or opens on: the pointer's, as the window is placed there,
    /// rather than the one with keyboard focus.
    static var screen: NSScreen? {
        if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "settings" }), let screen = window.screen {
            return screen
        }
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}

/// A caption that warns. The orange triangle carries the colour; the text keeps the label
/// colour, as orange text is hard to read on the light grouped form.
struct WarningCaption: View {
    let text: Text

    init(_ text: Text) {
        self.text = text
    }

    var body: some View {
        Label {
            text
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .font(.caption)
    }
}

/// Library operations implemented by the app delegate (they need panels and alerts).
struct LibraryActions: @unchecked Sendable {
    var rebuild: (BuildStyle) -> Void
    /// Each asks before replacing a grid with apps on it; `done` gets the outcome to show.
    var importAppGrid: (_ done: (@MainActor (String) -> Void)?) -> Void
    var importLaunchpad: (_ done: (@MainActor (String) -> Void)?) -> Void
    var loadFile: (_ done: (@MainActor (String) -> Void)?) -> Void
    /// `done` gets where the layout was saved; not called when cancelled or failed (already reported).
    var saveFile: (_ done: @escaping @MainActor (URL) -> Void) -> Void
    var addMissing: () -> Void
    var chooseApps: () -> Void
    /// Applies the shortcut in the preferences. A recorded one that macOS refuses is replaced
    /// by `fallback`, the shortcut from before recording, so a working one is what gets saved.
    var hotkeyChanged: (_ fallback: (keyCode: UInt32, modifiers: UInt32)?) -> Void
    var dockChanged: () -> Void
    var menuBarChanged: () -> Void
    var windowModeChanged: () -> Void
    var foldersChanged: () -> Void
    /// The pinch or hot corner setting changed.
    var gesturesChanged: () -> Void = {}
    /// Whether macOS refused the pinch the access it needs, and asking it for that access.
    var pinchUnavailable: () -> Bool = { false }
    var requestPinchAccess: () -> Void = {}
    /// Shows the grid with its Keyboard Shortcuts panel up.
    var showShortcuts: () -> Void = {}
    /// Shows the grid with its Spring Cleaning panel up.
    var showSpringCleaning: () -> Void = {}
}

struct GeneralSettings: View {
    @Environment(AppState.self) private var state
    @Environment(\.libraryActions) private var actions
    @State var loginEnabled = LoginItem.isRequested
    @State var loginStatus = LoginItem.statusDescription
    @State var loginNeedsApproval = LoginItem.needsApproval
    @State var loginError: String?

    var body: some View {
        @Bindable var prefs = state.prefs
        Form {
            Section("Shortcut") {
                HotkeyRecorder()
                Toggle("Enable global shortcut", isOn: $prefs.hotkeyEnabled)
                    .onChange(of: prefs.hotkeyEnabled) { actions?.hotkeyChanged(nil) }
                LabeledContent("Keys in the grid") {
                    Button("Show Keyboard Shortcuts") { actions?.showShortcuts() }
                }
            }
            Section("Startup & Visibility") {
                // The toggle shows what the system reports, so a failed change springs back.
                Toggle("Open at login", isOn: Binding(get: { loginEnabled }, set: { on in
                    var failure: String?
                    do { try LoginItem.set(on) } catch { failure = error.localizedDescription }
                    refreshLoginItem()
                    // After the refresh, which clears an error once the status changes.
                    loginError = failure
                }))
                LabeledContent("Login item status", value: loginStatus)
                if loginNeedsApproval {
                    Button("Open Login Items…") { LoginItem.openApprovalSettings() }
                }
                if let loginError { Text(loginError).foregroundStyle(.red).font(.caption) }
                Toggle("Show in Dock", isOn: $prefs.showInDock)
                    .disabled(prefs.showInDock && !prefs.showInMenuBar)
                    .onChange(of: prefs.showInDock) { actions?.dockChanged() }
                Toggle("Show in menu bar", isOn: $prefs.showInMenuBar)
                    .disabled(prefs.showInMenuBar && !prefs.showInDock)
                    .onChange(of: prefs.showInMenuBar) { actions?.menuBarChanged() }
                Picker("Menu bar icon", selection: $prefs.menuBarIconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { Text($0.label).tag($0) }
                }
                .disabled(!prefs.showInMenuBar)
                .onChange(of: prefs.menuBarIconStyle) { actions?.menuBarChanged() }
                Text("At least one of the Dock icon and the menu bar icon stays on.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Behaviour") {
                Toggle("Add newly installed apps automatically", isOn: $prefs.autoAddApps)
                    // At once, not at some later scan (or ⌘Z, which looks again too).
                    .onChange(of: prefs.autoAddApps) { if prefs.autoAddApps { state.rescan() } }
                // Not the excluded ones, which scans never add back.
                if !prefs.autoAddApps, case let waiting = state.missingApps.filter({ !state.grid.isExcluded($0) }).count, waiting > 0 {
                    Text("Turning this on also adds the \(waiting) installed apps that aren't on the grid, at its end.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Hide after opening an app", isOn: $prefs.hideAfterLaunch)
                if !prefs.hideAfterLaunch {
                    Text("Apps open behind the grid, so you can open several; the last one comes forward when the grid hides.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("Hide when clicking an empty area", isOn: $prefs.hideOnEmptyClick)
                Toggle("Hide when switching Spaces", isOn: $prefs.hideOnSpaceChange)
            }
            Section("Search") {
                Toggle("Find System Settings panes", isOn: $prefs.searchSettingsPanes)
                Text("Typing “bluetooth” or “dark mode” offers that pane of System Settings, after your apps.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Suggest apps", isOn: $prefs.showSuggestions)
                    .onChange(of: prefs.showSuggestions) { state.refreshSuggestions() }
                Text("Above the first page, a row of what you open most around this time of day; in the room left on the last page, what you opened last. Your pages stay as they are.")
                    .font(.caption).foregroundStyle(.secondary)
                #if !APP_STORE
                Toggle("Show recent documents", isOn: $prefs.showRecentDocuments)
                Text("Under an app found by search, and in its menu under Open Recent: the documents it opened lately, as its Dock menu lists them. ⌥⌘1–3 opens one.")
                    .font(.caption).foregroundStyle(.secondary)
                #endif
            }
            Section("Gestures") {
                Toggle("Pinch to open", isOn: $prefs.pinchToOpen)
                    .onChange(of: prefs.pinchToOpen) { actions?.gesturesChanged() }
                Text("Pinch with two fingers over the desktop, or with your thumb and three fingers anywhere once the system’s own pinch is off in Trackpad settings. The grid follows your fingers; open them again before letting go to put it back. Spread them on the grid to close it.")
                    .font(.caption).foregroundStyle(.secondary)
                if prefs.pinchToOpen, actions?.pinchUnavailable() == true {
                    Text("macOS hasn’t let LaunchGrid see trackpad pinches. Allow it under Privacy & Security › Input Monitoring; LaunchGrid only reads pinches there, never keys.")
                        .font(.caption).foregroundStyle(.orange)
                    Button("Allow Pinches…") { actions?.requestPinchAccess() }
                }
                Picker("Hot corner", selection: $prefs.hotCorner) {
                    ForEach(HotCorner.allCases) { Text($0.label).tag($0) }
                }
                .onChange(of: prefs.hotCorner) { actions?.gesturesChanged() }
                if prefs.hotCorner != .none {
                    Text("Rest the pointer in that corner to open or close the grid. A hot corner set in System Settings for the same corner acts too: pick another one for either.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            #if !APP_STORE
            Section("Actions") {
                TerminalPicker()
            }
            #endif
        }
        .formStyle(.grouped)
        // The login item can change in System Settings while this window stays open.
        .onAppear(perform: refreshLoginItem)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshLoginItem() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in refreshLoginItem() }
    }

    func refreshLoginItem() {
        // A change made since (in System Settings) settles what the last error was about.
        if loginError != nil, LoginItem.statusDescription != loginStatus { loginError = nil }
        loginEnabled = LoginItem.isRequested
        loginStatus = LoginItem.statusDescription
        loginNeedsApproval = LoginItem.needsApproval
    }
}

struct HotkeyRecorder: View {
    @Environment(AppState.self) private var state
    @Environment(\.libraryActions) private var actions
    @State var recording = false
    @State var monitor: Any?
    @State var hint: String?
    /// The window recording started in; recording stops when it loses key status.
    @State var window: NSWindow?
    @State var timeout: Task<Void, Never>?
    /// The shortcut from before recording, to go back to if macOS refuses the new one.
    @State var previous: (keyCode: UInt32, modifiers: UInt32)?
    /// While ⌘, ⌥ or ⌃ is held: whether a key reached us meanwhile. A combination macOS or
    /// another app takes (⌘Space for Spotlight) never arrives, so nothing would seem to happen.
    @State var keyWhileHeld: Bool?

    var body: some View {
        let prefs = state.prefs
        LabeledContent("Show / hide LaunchGrid") {
            HStack {
                // String(localized:), so the prompt is looked up: the ternary would otherwise make it a plain String.
                Button(recording ? String(localized: "Press a shortcut…") : KeyCombo.describe(keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)) {
                    recording ? stop() : start()
                }
                .frame(minWidth: 140)
                // Nothing to record for while the shortcut is off.
                .disabled(!prefs.hotkeyEnabled && !recording)
            }
        }
        // Closing Settings mid-recording must not leave the monitor up and the shortcut off.
        .onDisappear { if recording { stop() } }
        // Switching away mid-recording would leave the shortcut unregistered until Settings
        // came back; so would walking away.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            guard recording, note.object as? NSWindow === window else { return }
            // Focus went while ⌘, ⌥ or ⌃ was held and no key came: the combination opened
            // something else (⌘Space, Spotlight). Say so, rather than seem to ignore it.
            let taken = keyWhileHeld == false
            stop()
            if taken { hint = Self.takenHint }
        }
        if prefs.hotkeyEnabled, let conflict = KeyCombo.conflict(keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers) {
            let system = KeyCombo.conflictIsSystemSetting(keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
            WarningCaption(Text(!system ? "Also used for \(conflict). Pick another shortcut to keep it working."
                  : KeyCombo.readsSystemShortcuts
                  ? "Also used by macOS for \(conflict). Turn that shortcut off in System Settings › Keyboard › Keyboard Shortcuts, or pick another."
                  : "macOS uses this for \(conflict) unless that shortcut is off in System Settings › Keyboard › Keyboard Shortcuts. If it's on, turn it off or pick another."))
        }
        if prefs.hotkeyEnabled, let problem = state.hotkeyProblem, !recording {
            Label(problem, systemImage: "exclamationmark.octagon")
                .font(.caption).foregroundStyle(.red)
        }
        if let hint { Text(hint).font(.caption).foregroundStyle(.secondary) }
    }

    func start() {
        recording = true
        previous = (state.prefs.hotkeyKeyCode, state.prefs.hotkeyModifiers)
        hint = String(localized: "Include ⌘, ⌥ or ⌃ (⇧ can be added), or use a function key. Esc cancels.")
        HotkeyService.shared.unregister()
        window = NSApp.keyWindow
        timeout = Task {
            try? await Task.sleep(for: .seconds(30))
            if !Task.isCancelled, recording { stop() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let chord = UInt32(cmdKey | optionKey | controlKey)
            if event.type == .flagsChanged {
                if KeyCombo.carbonModifiers(event.modifierFlags) & chord != 0 {
                    if keyWhileHeld == nil { keyWhileHeld = false }
                } else if keyWhileHeld == false {
                    keyWhileHeld = nil
                    hint = Self.takenHint + " " + String(localized: "Esc cancels.")
                } else {
                    keyWhileHeld = nil
                }
                return event
            }
            if keyWhileHeld != nil { keyWhileHeld = true }
            let code = Int(event.keyCode)
            let mods = KeyCombo.carbonModifiers(event.modifierFlags)
            if code == 53 && mods == 0 { // Esc
                stop()
                return nil
            }
            // Shift alone would steal ordinary typing, e.g. ⇧A for a capital A.
            guard mods & chord != 0 || KeyCombo.functionKeys[code] != nil else { return nil }
            state.prefs.hotkeyKeyCode = UInt32(code)
            state.prefs.hotkeyModifiers = mods
            stop()
            return nil
        }
    }

    static var takenHint: String {
        String(localized: "Nothing recorded? macOS or another app already uses that shortcut: try another.")
    }

    func stop() {
        recording = false
        hint = nil
        keyWhileHeld = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        window = nil
        timeout?.cancel()
        timeout = nil
        actions?.hotkeyChanged(previous)
        previous = nil
    }
}
