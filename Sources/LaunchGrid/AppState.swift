import AppKit
import Observation
import SwiftUI
import LaunchGridCore

/// Inline text editing requested by the UI (rename, page title).
/// What a scan saw of the disk besides the apps, read with it.
struct DiskState: Equatable, Sendable {
    /// Scan folders that didn't exist.
    var missingRoots: [String] = []
    /// Of the folders the scan couldn't list, those that exist.
    var unreadable: [String] = []
    /// Names of mounted volumes; nil until read.
    var mountedVolumes: Set<String>?

    nonisolated static func read(roots: [String], unlisted: [String]) -> DiskState {
        let fm = FileManager.default
        return DiskState(missingRoots: roots.filter { !fm.fileExists(atPath: $0) },
                         unreadable: unlisted.filter { fm.fileExists(atPath: $0) },
                         mountedVolumes: Volume.mountedNames())
    }
}

struct TextEditRequest: Identifiable {
    /// By ID, not index: a rescan can remove pages while the edit is open.
    enum Target { case item(UUID), pageTitle(UUID) }
    let id = UUID()
    var target: Target
    var title: String
    var text: String

    var isPageTitle: Bool {
        if case .pageTitle = target { true } else { false }
    }
}

@MainActor @Observable
final class AppState {
    let prefs: Preferences
    @ObservationIgnored let store: GridStore

    // MARK: Model

    private(set) var grid: Grid {
        didSet { gridGeneration &+= 1; scheduleSave() }
    }
    /// Bumped on every grid change; keys the search cache without comparing grids.
    @ObservationIgnored private var gridGeneration = 0
    /// `gridGeneration` as of the last save (or load), so saving an unchanged grid doesn't
    /// replace the backup of the save before it with a copy of the same one.
    @ObservationIgnored private var savedGeneration = 0
    @ObservationIgnored private var searchCache: (query: String, generation: Int, usage: Int, panes: Bool, results: [Search.Match])?
    /// Bumped by each open recorded in `prefs.usage`, which search ranks by.
    private var usageGeneration = 0
    private(set) var installed: [InstalledApp] = []
    @ObservationIgnored private(set) var installedByPath: [String: InstalledApp] = [:]
    /// The scan's paths in lower case: the disk ignores case, so a tile at zoom.us.app whose
    /// app is now Zoom.us.app is the scan's app, not one outside the scan folders.
    @ObservationIgnored private var installedFoldedPaths: Set<String> = []
    /// Real paths of apps the scan found through a symlink, to the paths it lists them at.
    @ObservationIgnored private var pathAliases: [String: String] = [:]
    /// Paths of apps any scan this run (or the last scan of the run before) found, and those
    /// found before the latest scan: a tile whose app is gone doesn't become a copy that was
    /// there beside it all along, the first scan after a launch included.
    @ObservationIgnored private var everInstalled: Set<String> = []
    @ObservationIgnored private var installedBefore: Set<String> = []
    /// Apps on the grid from outside the scan folders, read off the main thread with each
    /// scan. `outsideChecked` holds every path looked at, found or not, and `outsideExisting`
    /// those with something on disk (an app, or a bundle that couldn't be read).
    @ObservationIgnored private var outsideApps: [String: InstalledApp] = [:]
    @ObservationIgnored private var outsideChecked: Set<String> = []
    @ObservationIgnored private var outsideExisting: Set<String> = []
    /// Paths being read off the main thread for `reconcile()`, which runs again once they are.
    @ObservationIgnored private(set) var outsideReading: Set<String> = []
    /// A completed scan replaces the outside-app snapshot and supersedes reads already in flight.
    @ObservationIgnored private var outsideReadGeneration = 0
    /// The outside-app read itself; tests can hold a read while a newer scan arrives.
    @ObservationIgnored var outsideReader: @Sendable ([String]) -> OutsideRead = { AppState.readOutsideApps($0) }
    /// Folders the last scan couldn't list (denied, stalled, a lapsed bookmark): their apps
    /// went unseen, not away. Observed, so Settings can point them out.
    private(set) var unlistedFolders: [String] = []
    /// What the disk looked like at the last scan, read with it off the main thread: a stalled
    /// volume would otherwise hang reconciling, undo and Settings at each look. Observed, for
    /// Settings' folder warnings.
    private var disk = DiskState()
    /// LaunchGrid's own bundle ID: it never belongs on its own grid.
    @ObservationIgnored var ownBundleID = Bundle.main.bundleIdentifier
    private(set) var hasGridFile: Bool {
        // Spring cleaning counts from the first layout.
        didSet { if hasGridFile && !oldValue { trackLastUse() } }
    }
    /// Whether a scan has found the installed apps yet: building before then would lay out
    /// none of them, or none with their category.
    private(set) var hasScanned = false
    /// An empty scan can remove missing apps only after at least one root was listed.
    @ObservationIgnored private var lastScanHadReadableRoot = false
    /// A build asked for before the first scan finished, made once it has.
    @ObservationIgnored private var buildAfterScan: BuildStyle?
    /// Set when the saved layout could not be loaded at launch and was moved aside.
    private(set) var loadProblem: (message: String, backup: URL)?
    /// Set when an unreadable layout was replaced by the previous save, or entries of it had to
    /// be left out, to tell the person once.
    @ObservationIgnored var recoveryNotice: (title: String, message: String, file: URL)?

    @ObservationIgnored private var undoStack: [Grid] = []
    @ObservationIgnored private var redoStack: [Grid] = []
    private var historyGrids: [Grid] { undoStack + redoStack }
    private(set) var canUndo = false
    private(set) var canRedo = false
    static let undoLimit = 50

    // MARK: UI state

    var currentPage = 0 {
        didSet { if isShown && currentPage != oldValue { Sounds.play(.page) } }
    }
    var openFolderID: UUID?
    var folderPage = 0
    var query = "" {
        didSet {
            queryCaret = query.count
            if query != oldValue {
                searchPage = 0
                // Nothing to focus when nothing matches: ⌃Return then opens the page's menu.
                // An answer (a sum, a conversion) comes first: Return copies it.
                focusIndex = query.isEmpty || allSearchResults.isEmpty || searchAnswer != nil ? nil : 0
                if !query.isEmpty { noteTip(.typeToSearch) }
                if isShown, searchAnswer != nil { celebrate(.answer) }
            }
            // However the search ended (a page jump, a reveal, hiding), the folder it started
            // in is no longer one to go back to.
            if query.isEmpty {
                // A reveal or page jump can end a search without reopening its folder.
                // As when closing it directly, don't leave its apps selected out of sight.
                if let folder = folderBeforeSearch, openFolderID != folder.id,
                   let members = grid.folder(folder.id)?.itemIDs {
                    selection.subtract(members)
                }
                folderBeforeSearch = nil
            }
        }
    }
    /// Caret in the search, in characters. Setting `query` puts it at the end.
    private(set) var queryCaret = 0
    /// Page of ranked search matches currently shown.
    var searchPage = 0
    /// The search with its caret, for keyboard editing.
    var searchLine: TextLine {
        get { TextLine(text: query, caret: queryCaret) }
        set { query = newValue.text; queryCaret = newValue.caret }
    }
    var editing = false { didSet { if !editing { selection.removeAll() } } }
    var selection: Set<UUID> = [] {
        didSet { if selection.isEmpty { selectionAnchor = nil; shiftRange = [] } }
    }
    /// Where ⇧-click ranges start: the item last clicked without ⇧.
    @ObservationIgnored private var selectionAnchor: UUID?
    /// What the last ⇧-click added; the next one replaces it, as in Finder.
    @ObservationIgnored private var shiftRange: Set<UUID> = []
    /// Keyboard focus: index on the current page, folder or search results.
    var focusIndex: Int?
    var textEdit: TextEditRequest?
    var toast: String?
    /// The toast tells of a change ⌘Z undoes: it shows an Undo button.
    var toastUndoable = false
    /// The item being opened as the grid hides: it zooms toward you while the rest recede.
    var launchingID: UUID?
    /// The opened app's icon on its way to its window (`LaunchFlight`), when it has one in view.
    var launchFlight: LaunchFlight?
    /// Hiding for a flight: the grid fades inside the window while the flying icon stays, and
    /// the window itself goes once it has landed (`AppDelegate`'s `onHideForLaunch`).
    var flightFading = false
    /// The last item opened with the grid staying up, and a count that bumps on each open, so
    /// its tile pulses every time.
    var launchPulse: (id: UUID, count: Int) = (UUID(), 0)
    /// The folder whose contents fan out above its tile while the pointer rests on it.
    var peekFolderID: UUID?
    /// Something the grid can do that's been tried: kept, so the first answer's flourish
    /// doesn't greet someone who has used search before (`First`).
    enum Tip: String, CaseIterable {
        case typeToSearch, holdCommand, allShortcuts, dropFile
    }

    /// The tip to show now, if any: the first not yet done.
    var currentTip: Tip? {
        Tip.allCases.first { !prefs.tipsSeen.contains($0.rawValue) }
    }

    /// Notes that a tip's advice was taken (or the tip dismissed): it doesn't show again.
    func noteTip(_ tip: Tip) {
        if !prefs.tipsSeen.contains(tip.rawValue) { prefs.tipsSeen.insert(tip.rawValue) }
    }

    /// Things done for the first time, each marked once with a flourish: the first answer
    /// shimmers and says Return copies it, the first folder and the first action run each get a
    /// message with a sparkle saying what to try next.
    enum First: String, CaseIterable {
        case answer, folder, action
    }

    /// The first being marked right now, for the views that make the flourish.
    private(set) var celebrating: First?
    /// Bumped with each flourish, so the same one can play again in the tests and debug scripts.
    private(set) var celebrationCount = 0
    /// The toast has a sparkle: it tells of a first.
    private(set) var toastSparkles = false

    /// Marks a first, once ever: returns whether it was one.
    @discardableResult
    func celebrate(_ first: First) -> Bool {
        guard !prefs.firstsSeen.contains(first.rawValue) else { return false }
        prefs.firstsSeen.insert(first.rawValue)
        celebrating = first
        celebrationCount &+= 1
        let count = celebrationCount
        switch first {
        case .answer: break
        case .folder: showToast(String(localized: "Your first folder. Click its name to rename it."), sparkles: true)
        case .action: showToast(String(localized: "Your first action ran. Give it a keyword to run it from search."), sparkles: true)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            if self?.celebrationCount == count { self?.celebrating = nil }
        }
        return true
    }

    /// In `Preferences.firstsSeen` once the layout has been looked at for firsts already had.
    static let firstsChecked = "checked"

    /// Someone who had made folders or run actions before firsts were marked has had those
    /// firsts. Looked at once: a layout made since (by category, with its folders) is the one
    /// whose own firsts are still to come.
    private func noteFirstsAlreadyHad() {
        var seen = prefs.firstsSeen
        seen.insert(Self.firstsChecked)
        if grid.pages.contains(where: { $0.items.contains { $0.folder != nil } }) { seen.insert(First.folder.rawValue) }
        if prefs.usage.entries.keys.contains(where: { $0.hasPrefix("action:") }) { seen.insert(First.action.rawValue) }
        // Search was used before: answers have likely been seen.
        if prefs.tipsSeen.contains(Tip.typeToSearch.rawValue) && !prefs.usage.entries.isEmpty { seen.insert(First.answer.rawValue) }
        if seen != prefs.firstsSeen { prefs.firstsSeen = seen }
    }

    /// The grid's size while a pinch opens or closes it (`OverlayController.pinchChanged`).
    var pinchScale: CGFloat = 1
    /// Where the grid was called from this time, in the overlay's coordinates (the pointer at
    /// the shortcut, a hot corner, the menu-bar icon): its tiles come out of there. Nil: the middle.
    var showOrigin: CGPoint?
    /// What's opened most around this time of day, worked out as the grid shows, for the row
    /// above the first page (`SuggestionsRow`); empty unless that's turned on.
    private(set) var suggestions: [GridItem] = []
    /// What was opened last, latest first, for the room left on the last page (`RecentShelf`);
    /// empty unless suggestions are turned on.
    private(set) var recents: [GridItem] = []
    /// The one item opened around this time of day far more than anything else
    /// (`Usage.prediction`): shown on the page, the grid comes up with the keyboard focus on
    /// it, so the shortcut and Return open it. Nil unless suggestions are turned on.
    private(set) var predictedID: UUID?
    /// Files dragged over the grid (`FileDrop.swift`).
    var fileDrag: FileDrag?
    @ObservationIgnored var fileDwell: FileDwell?
    /// Drags a tile off the grid, wired by the overlay: returns whether it took the gesture.
    @ObservationIgnored var onDragOut: (GridItem, URL) -> Bool = { _, _ in false }

    /// ⌘ held down alone for a moment: the shortcuts show (numbers on search results and page
    /// dots, a strip of the rest).
    var commandHeld = false {
        // Let go after the shortcuts showed: the tour's last step is done.
        didSet { if !commandHeld && oldValue { tourDid(.releasedCommand) } }
    }
    /// The Keyboard Shortcuts panel is up over the grid (⌘/, the ⋯ menu, search, the menu-bar
    /// and Dock menus): every key the grid takes, by what it's for.
    var showingShortcuts = false {
        didSet { if showingShortcuts { commandHeld = false; noteTip(.allShortcuts) } }
    }
    /// The Spring Cleaning panel is up over the grid: what hasn't been used for a while, to put
    /// away in the attic or remove (`SpringCleaningPanel`).
    var showingSpringCleaning = false {
        didSet { if showingSpringCleaning { commandHeld = false } }
    }
    /// The rows unticked in the Spring Cleaning panel; every row starts ticked.
    var cleaningUnticked: Set<UUID> = []
    /// A panel over the grid has the keys and the pointer: Keyboard Shortcuts or Spring Cleaning.
    var panelUp: Bool { showingShortcuts || showingSpringCleaning }
    /// The time, for spring cleaning; the debug scripts move it on.
    @ObservationIgnored var clock: () -> Date = { Date() } { didSet { refreshCleaningDay() } }
    /// The day spring cleaning's fades were worked out for: observed, so tiles fade a little
    /// more on the first show of each day without redrawing at every show.
    var cleaningDay = 0
    /// Apps opened behind the grid (it stays up) that haven't finished launching: a ring turns
    /// around their tiles, as the Dock bounces their icons, which the grid covers.
    var launchingApps: Set<UUID> = []
    /// A dropped icon gliding into its place (or into the folder it joined).
    var landing: Landing?
    /// Bundle IDs and paths of the apps running, for the dot under their icons.
    var runningApps: Set<String> = []
    /// The mouse button is held down over the grid: the tile under the pointer sinks in.
    var mouseDown = false
    /// Set when the first layout is made: the next show builds the grid in with a flourish.
    var introPending = false
    /// The first-run tour's step being shown (`Tour.swift`); nil when there's no tour.
    var tourStep: TourStep?
    /// The tour is to start at the next show: the first layout was just made.
    @ObservationIgnored var tourPending = false
    /// Types the tour's example into the search field, a letter at a time.
    @ObservationIgnored var tourTyping: Task<Void, Never>?
    /// The page (or the open folder's) bouncing at its first or last page: no page to turn to.
    @ObservationIgnored private var bouncing = false
    /// Bounces so far, for the debug scripts.
    @ObservationIgnored private(set) var bounceCount = 0
    /// Bumped when cached icons were dropped, so icon views load them again.
    var iconGeneration = 0
    /// Horizontal offset of the pager while a trackpad swipe is in progress.
    var swipeOffset: CGFloat = 0
    /// The same for the open folder's page.
    var folderSwipeOffset: CGFloat = 0
    var isShown = false
    /// Counts the times the overlay was shown, for what refreshes on each show but not on
    /// hiding (the background picture).
    private(set) var showCount = 0
    /// The display the overlay is on, whose wallpaper the background shows.
    var screenID: CGDirectDisplayID = 0
    /// The background's own colour, which the glass over the grid takes on
    /// (`Preferences.tintFromBackground`); nil for a grey one, or until it has been read.
    var backgroundTint: IconProvider.Tint?
    /// The Dock's badge on each app, by the app's path, while the grid is up and
    /// `Preferences.showDockBadges` is on (`DockBadges`).
    var dockBadges: [String: String] = [:]
    /// The recent documents shown under the search results, for ⌥⌘1–3: the app's path and
    /// the documents (`RecentStrip`).
    var shownRecents: (appPath: String, urls: [URL])?
    /// Why the global shortcut could not be registered, shown in Settings.
    var hotkeyProblem: String?
    /// The Settings window's tab, by its label.
    var settingsTab = "General"
    /// The Settings window's height when the debug script sets one; otherwise each tab's own.
    var settingsHeight: CGFloat?
    let drag = DragController()

    // MARK: Hooks wired by the app delegate

    @ObservationIgnored var onHide: () -> Void = {}
    /// Hides without handing focus back, so the app being launched (or Finder) can take it.
    @ObservationIgnored var onHideForLaunch: () -> Void = {}
    /// A rect in global display points (top-left origin, as Core Graphics has them) in root
    /// coordinates, wired by the overlay; nil while it isn't up.
    @ObservationIgnored var rootRect: (CGRect) -> CGRect? = { _ in nil }
    /// An app opened behind the grid, which stayed up: it comes forward when the grid hides.
    @ObservationIgnored var onLaunchedBehind: (NSRunningApplication) -> Void = { _ in }
    @ObservationIgnored var onError: (_ title: String, _ detail: String) -> Void = { _, _ in }
    /// A failed save, told with ways to keep the layout meanwhile; `onError` when not set.
    @ObservationIgnored var onSaveFailure: ((_ title: String, _ detail: String) -> Void)?
    @ObservationIgnored var onOpenSettings: () -> Void = {}
    @ObservationIgnored var onAddMissing: () -> Void = {}
    /// Opens the ⋯ menu under its button (`OverlayController.showPageMenu`).
    @ObservationIgnored var onShowPageMenu: () -> Void = {}
    /// An extra scan folder was followed to where it moved, outside a rescan: watch and scan it there.
    @ObservationIgnored var onScanFoldersMoved: () -> Void = {}
    /// Opens the action editor on an action, or on a new one (nil) for the page with that ID.
    @ObservationIgnored var onEditAction: (_ action: Action?, _ pageID: UUID?) -> Void = { _, _ in }
    /// The open action editor, for the debug scripts and UI scenarios to drive.
    @ObservationIgnored var actionEditor: ActionEditorModel?
    /// After each save, with the paths of every app the grid, its undo history or its
    /// recently pruned apps still refer to; access kept to any other app can go.
    @ObservationIgnored var onAppPathsInUse: (Set<String>) -> Void = { _ in }
    /// Opens what actions name. Tests swap in one that records instead.
    @ObservationIgnored var actionRunner = ActionRunner()
    /// Commands and scripts running in the background, by action. Not saved in the layout.
    private(set) var runningActions: [UUID: RunHandle] = [:]
    /// Background runs the action editor's Test started, by run, until they end: kept here, not
    /// in the editor, so quitting stops them even for a draft never saved or an editor closed
    /// while it waits.
    @ObservationIgnored private(set) var testRuns: [UUID: CodeRun] = [:]
    /// How each action's last background run ended, by action. Not saved in the layout.
    private(set) var lastRun: [UUID: RunResult] = [:]
    /// The scripts in the Application Scripts folder, looked at each time the grid shows; nil
    /// until then. A script action whose file isn't among them shows as unavailable.
    var scriptNames: Set<String>?
    /// Asked before running another copy of an action that's still running; true runs it.
    @ObservationIgnored var onConfirmRunAgain: (Action) -> Bool = { _ in false }
    /// Shows the last output of an action's run.
    @ObservationIgnored var onShowLastOutput: (Action) -> Void = { _ in }

    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var toastPostedAt = Date.distantPast
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var rescanQueued = false
    /// Completions waiting for the queued scan: the one under way may predate what they need.
    @ObservationIgnored private var queuedCompletions: [@MainActor () -> Void] = []
    /// Bumped by each scan started, so a scan's watchdog knows its own.
    @ObservationIgnored private var scanGeneration = 0
    /// Set when the scan under way took too long and what waited for it was let go.
    @ObservationIgnored private var scanOverdue = false
    /// How long a scan may take before what waits for it goes ahead without it; tests shorten it.
    @ObservationIgnored var scanTimeout: Duration = .seconds(60)
    /// The scan itself; tests swap in a fake.
    @ObservationIgnored var scanner: @Sendable ([URL]) -> AppScanner.ScanResult = { AppScanner.scanReporting(roots: $0) }
    /// Set when an unreadable layout couldn't be moved aside (or a partly readable one copied
    /// aside): saving would replace it.
    @ObservationIgnored private var savesBlocked = false
    /// Why saves are blocked, for when one is tried.
    @ObservationIgnored private var savesBlockedDetail: String?

    init(prefs: Preferences, store: GridStore) {
        self.prefs = prefs
        self.store = store
        everInstalled = Set(prefs.scannedPaths)
        var loaded: Grid?
        var skipped = 0
        if store.exists {
            do {
                (loaded, skipped) = try store.loadCountingSkipped()
            } catch {
                // Keep the file for inspection (or for the newer version) and start fresh.
                let newer = if case GridFileError.unsupportedVersion = error { true } else { false }
                // The file a symlink points at, set aside beside its backup: moving the link
                // would lose both, and the next save would write a file over the link.
                let file = store.fileURL
                let backup = Self.recoveryFileURL(for: file, kind: newer ? "newer" : "corrupt")
                do {
                    try FileManager.default.moveItem(at: file, to: backup)
                    NSLog("LaunchGrid: could not load grid (\(error)); moved to \(backup.path)")
                    if !newer, let previous = try? store.loadBackup() {
                        // An earlier save: at most about `backupInterval` behind.
                        NSLog("LaunchGrid: restored the previous save from \(store.backupURL.path)")
                        loaded = previous
                        recoveryNotice = (
                            String(localized: "Your layout was restored from the previous save"),
                            String(localized: "Your saved layout could not be read, so LaunchGrid restored an earlier save. Changes from the last few minutes may be missing; the unreadable file was kept as \(backup.lastPathComponent)."),
                            backup)
                    } else {
                        // The next saves replace the backup with the new layout: set the one that
                        // couldn't be read fully aside too, under a name rotation leaves alone.
                        var keptBackup: URL?
                        if !newer && FileManager.default.fileExists(atPath: store.backupURL.path) {
                            let aside = Self.recoveryFileURL(for: file, kind: "partial-backup")
                            do {
                                try FileManager.default.moveItem(at: store.backupURL, to: aside)
                                keptBackup = aside
                            } catch {
                                NSLog("LaunchGrid: could not set the unreadable backup aside (\(error))")
                            }
                        }
                        let message = newer
                            ? String(localized: "Your saved layout was made by a newer version of LaunchGrid. It was kept as \(backup.lastPathComponent).")
                            : keptBackup.map { String(localized: "Your saved layout could not be read and was kept as \(backup.lastPathComponent). Its previous-save backup also could not be read completely and was kept as \($0.lastPathComponent).") }
                                ?? String(localized: "Your saved layout could not be read, so it was set aside as \(backup.lastPathComponent).")
                        loadProblem = (message, backup)
                    }
                } catch let moveError {
                    // It stays where it is, the only copy: don't save over it until it's gone.
                    NSLog("LaunchGrid: could not load grid (\(error)) nor move it aside (\(moveError)); not saving over it")
                    savesBlocked = true
                    let name = store.url.lastPathComponent
                    let message = newer
                        ? String(localized: "Your saved layout was made by a newer version of LaunchGrid and couldn't be set aside, so LaunchGrid won't save over it. Move \(name) elsewhere and your changes will be saved.")
                        : String(localized: "Your saved layout could not be read and couldn't be set aside, so LaunchGrid won't save over it. Move \(name) elsewhere and your changes will be saved.")
                    loadProblem = (message, store.url)
                }
            }
        }
        // Older files have no setup marker. Apps or restoration records still identify
        // their existing layout, and the next edit saves the marker even if it empties it.
        // Actions alone don't: they came after the marker, so a file holding them without it
        // was saved before the first layout (New Action… from the welcome window's menu bar).
        let hasLayout = loaded.map { $0.hasCreatedLayout || !$0.allApps.isEmpty || !$0.recentlyPruned.isEmpty } ?? false
        hasGridFile = hasLayout
        if hasLayout { loaded?.hasCreatedLayout = true }
        grid = loaded ?? Grid()
        if let legacy = prefs.legacyAtticID(for: grid) {
            grid.atticFolderID = legacy
            savedGeneration = gridGeneration &- 1
        }
        if hasLayout && !prefs.firstsSeen.contains(Self.firstsChecked) { noteFirstsAlreadyHad() }
        if skipped > 0 { keepPartlyReadFile(skipped: skipped) }
        // The unreadable file is gone: write the restored layout back before anything else
        // can go wrong, or the next launch would find no layout at all.
        if recoveryNotice != nil && !savesBlocked { scheduleSave() }
        trackLastUse()
    }

    /// Keep each damaged file under a distinct name, even after a second launch in the
    /// same second or when someone already has a file with the old timestamp-only name.
    private static func recoveryFileURL(for file: URL, kind: String) -> URL {
        file.deletingPathExtension()
            .appendingPathExtension("\(kind)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
    }

    /// Some entries of the saved layout couldn't be read and were left out: a copy of the
    /// file as it was is kept aside, as saves and backups will soon replace it with the rest.
    private func keepPartlyReadFile(skipped: Int) {
        let file = store.fileURL
        let copy = Self.recoveryFileURL(for: file, kind: "partial")
        do {
            try FileManager.default.copyItem(at: file, to: copy)
            NSLog("LaunchGrid: \(skipped) entries of the grid could not be read; kept a copy at \(copy.path)")
            // The file still holds them, unchanged since loading: count it as unsaved, so the save
            // `init` schedules writes the rest back and the next launch doesn't ask again.
            savedGeneration = gridGeneration &- 1
            recoveryNotice = (
                String(localized: "Part of your layout could not be read"),
                String(localized: "\(skipped) entries in your saved layout could not be read and were left out. The file as it was is kept as \(copy.lastPathComponent)."),
                copy)
        } catch {
            // Without a copy, saving would lose the entries for good.
            NSLog("LaunchGrid: \(skipped) entries of the grid could not be read nor the file copied (\(error)); not saving over it")
            savesBlocked = true
            let message = String(localized: "\(skipped) entries in your saved layout could not be read, and the file couldn't be copied aside, so LaunchGrid won't save over it. Move \(store.url.lastPathComponent) elsewhere and your changes will be saved.")
            loadProblem = (message, store.url)
            savesBlockedDetail = message
            // The rest loaded, so the welcome window, which tells of `loadProblem`, won't open.
            recoveryNotice = (String(localized: "Part of your layout could not be read"), message, store.url)
        }
    }

    // MARK: Mutations

    /// Applies a user-visible change as one undo step.
    func apply(_ change: (inout Grid) -> Void) {
        var g = grid
        change(&g)
        guard g != grid else { return }
        undoStack.append(grid)
        if undoStack.count > Self.undoLimit { undoStack.removeFirst() }
        redoStack.removeAll()
        let old = grid
        grid = g
        afterChange(from: old)
    }

    /// Replaces the whole grid (import, rebuild, load) as one undo step. `keepingActions`
    /// carries the current actions over to `new` (a rebuild or an import of apps only, which
    /// would otherwise drop them); a grid file brings its own.
    func replaceGrid(_ new: Grid, keepingActions: Bool = false) {
        var new = new
        new.hasCreatedLayout = true
        if let legacy = prefs.legacyAtticID(for: new) { new.atticFolderID = legacy }
        // A loaded file can reuse the same IDs. Close against the old layout so its
        // folder selection cannot survive out of sight in the replacement.
        if openFolderID != nil { closeFolder() }
        // Actions made before the first layout (New Action… in the menu bar or Settings) go on
        // it, or building it would drop them.
        if keepingActions || !hasGridFile {
            for action in grid.allActions where new.item(action.id) == nil { new.addAction(action) }
        }
        if !hasGridFile {
            introPending = !Motion.reduced
            tourPending = Self.toursByItself && !prefs.firstsSeen.contains(Self.tourSeen)
            prefs.firstsSeen.insert(Self.firstsChecked)
            // Nothing worth undoing back to (first run), whatever was changed before it (the grid
            // size). Redo history would replay edits of the empty grid over the new one.
            undoStack.removeAll()
            redoStack.removeAll()
            let old = grid
            grid = new
            afterChange(from: old)
        } else {
            apply { $0 = new }
        }
        hasGridFile = true
        currentPage = 0
        openFolderID = nil
        folderPage = 0
        // Replacing a layout leaves the old page or folder. Its focused index may not
        // exist on the first page; search results keep their independently adjusted focus.
        if query.isEmpty { focusIndex = nil }
        reconcile()
        IconProvider.shared.prewarm(grid.allApps.map(\.path))
    }

    /// A loaded or imported layout with the user's current exclusions added to its own, minus
    /// the apps it has on it: apps excluded earlier stay out unless the layout includes them.
    nonisolated static func keepingExclusions(_ current: Set<String>, in new: Grid, installed: [InstalledApp] = []) -> Grid {
        var new = new
        new.removedBundleIDs.formUnion(current)
        let included = new.allApps.map { InstalledApp(bundleID: $0.bundleID, path: $0.path, name: $0.name) }
        // Including one copy turns a bundle-wide exclusion into exclusions for the other
        // known copies, just as Choose Apps does. Clearing the bundle ID alone revives them.
        new.setExcluded(include: included, exclude: [], among: installed + included)
        return new
    }

    func handleUndoShortcut(_ modifiers: NSEvent.ModifierFlags) {
        showingSpringCleaning = false
        modifiers.contains(.shift) ? redo() : undo()
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(grid)
        restore(previous)
        tourDid(.undid)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(grid)
        restore(next)
    }

    private func restore(_ snapshot: Grid) {
        let old = grid
        grid = snapshot
        afterChange(from: old)
        showChange(from: old)
        // The snapshot predates later scans; bring it up to date with the disk.
        reconcile()
    }

    /// After an undo or redo, goes to a page it brought back (a deleted page, one a move
    /// emptied), else to the page it changed when the page shown is untouched, so the step is seen.
    private func showChange(from old: Grid) {
        guard query.isEmpty, grid.pages.indices.contains(currentPage) else { return }
        let before = Dictionary(old.pages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let back = grid.pages.indices.filter { before[grid.pages[$0].id] == nil }
        let changed = grid.pages.indices.filter { before[grid.pages[$0].id] != grid.pages[$0] }
        let target = back.contains(currentPage) ? nil
            : back.first ?? (changed.contains(currentPage) ? nil : changed.first)
        guard let page = target else { return }
        if openFolderID != nil { closeFolder() }
        goToPage(page)
    }

    private func afterChange(from old: Grid) {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
        // A slot can now hold a different app after a scan, removal or sort. Remember
        // the focused item's identity before adjusting pages and folder visibility.
        let focusedID: UUID? = focusIndex.flatMap { i in
            let ids: [UUID]
            if !query.isEmpty {
                ids = rankedResults(in: old, query: query, panes: prefs.searchSettingsPanes)
                    .dropFirst(SearchLayout.pageStart(searchPage, grid: old))
                    .prefix(SearchLayout.capacity(page: searchPage, grid: old)).map(\.id)
            } else if let id = openFolderID, let folder = old.folder(id) {
                ids = folder.items.map(\.id)
            } else {
                ids = old.pages.indices.contains(currentPage) ? old.pages[currentPage].items.map(\.id) : []
            }
            return ids.indices.contains(i) ? ids[i] : nil
        }
        // The page shown stays the same page when pages before it come or go (a rescan
        // emptying one), not whichever now has its number.
        if old.pages.indices.contains(currentPage) {
            let pageIndex = { (id: UUID) in self.grid.pages.firstIndex { $0.id == id } }
            if let p = pageIndex(old.pages[currentPage].id) {
                currentPage = p
            } else {
                // The page shown went (its last items removed): back to the one before it, as
                // deleting a page does, with focus on its last item rather than whichever item
                // now has the focused one's number.
                currentPage = old.pages[..<currentPage].reversed().lazy.compactMap { pageIndex($0.id) }.first ?? 0
                // An open folder that went with the page has no slot left to return to either.
                if focusIndex != nil, query.isEmpty, openFolderID.map({ grid.folder($0) == nil }) ?? true { focusIndex = Int.max }
            }
        }
        currentPage = min(currentPage, grid.pages.count - 1)
        // The open folder's slot on its page, when it went (its last item removed): the focus
        // inside it lands there, on the item that took its place.
        var vanishedFolderSlot: Int?
        if let id = openFolderID {
            if grid.folder(id) != nil, let location = grid.locate(id) {
                // An insertion or restoration can spill the open folder onto another page.
                // Keep its background and the focus returned on closing with its icon.
                currentPage = location.page
            } else {
                if let location = old.locate(id), location.folderIndex == nil,
                   let p = grid.pages.firstIndex(where: { $0.id == old.pages[location.page].id }) {
                    currentPage = p
                    vanishedFolderSlot = location.index
                }
                openFolderID = nil
            }
        }
        // A folder that lost its last page's apps shrinks; don't leave the view on a page it no longer has.
        if let f = openFolder {
            folderPage = max(0, min(folderPage, FolderLayout.pageCount(apps: f.items.count, grid: grid) - 1))
        }
        if !query.isEmpty {
            searchPage = min(searchPage, searchPageCount - 1)
            if let focusedID, let index = allSearchResults.firstIndex(where: { $0.id == focusedID }) {
                searchPage = SearchLayout.page(of: index, grid: grid)
                focusIndex = index - SearchLayout.pageStart(searchPage, grid: grid)
            }
        }
        if let i = focusIndex {
            let ids = !query.isEmpty ? searchResults.map(\.id) : openFolder?.items.map(\.id) ?? currentItems.map(\.id)
            // Keep the same item when it is still in this view. If it left, focus the
            // item taking its slot, or the last item when the view became shorter.
            focusIndex = ids.isEmpty ? nil : focusedID.flatMap { ids.firstIndex(of: $0) } ?? min(vanishedFolderSlot ?? i, ids.count - 1)
            // Insertions and removals can move the focused app across a folder page
            // boundary too, even when the grid dimensions haven't changed.
            if query.isEmpty, openFolder != nil, let focusIndex {
                folderPage = focusIndex / FolderLayout.perPage(grid)
            }
        }
        pruneSelection()
        trackLastUse()
    }

    /// Keep selections inside folders only while that folder is visible (or hidden by search).
    private func pruneSelection() {
        selection = selection.filter { id in
            guard let loc = grid.locate(id) else { return false }
            // Undo or loading can put a selected top-level app inside a closed folder.
            // Keep folder selections only where they can be seen, or while a search
            // temporarily hides that folder. A drag manages its selection after the drop.
            guard !drag.active, loc.folderIndex != nil else { return true }
            let folderID = grid.pages[loc.page].items[loc.index].id
            return folderID == openFolderID || (!query.isEmpty && folderID == folderBeforeSearch?.id)
        }
    }

    // MARK: Persistence

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.saveInBackground()
        }
    }

    /// Set once a failed save was reported, so a failing disk doesn't alert on every change.
    @ObservationIgnored private var saveFailureReported = false
    /// Why the last `saveNow` failed.
    @ObservationIgnored private(set) var lastSaveError: Error?
    /// What to tell the person about the last failed save, for `reportLastSaveFailure()`.
    @ObservationIgnored private var lastSaveFailureDetail: String?
    /// A failed backup refresh does not mean the current layout failed to save.
    @ObservationIgnored private var lastBackupFailureDetail: String?
    @ObservationIgnored private var backupFailureReported = false
    /// Writes the saves in order, off the main thread unless one has to be done now.
    @ObservationIgnored private(set) lazy var writer = LayoutWriter(store: store)
    /// Counts the writes handed to `writer`, so a write knows whether a later one is queued.
    @ObservationIgnored private var lastWriteSerial = 0
    /// Completion tasks can reach the main actor out of order even though disk writes are serial.
    @ObservationIgnored private var lastFinishedWriteSerial = 0

    /// Saves the grid now, unless it is unchanged since the last save; false when that failed.
    /// Waits for the disk, so it is for quitting; `saveInBackground` doesn't hold up the screen.
    @discardableResult
    func saveNow(reportingFailure: Bool = true) -> Bool {
        guard let generation = prepareSave(reportingFailure: reportingFailure) else { return lastSaveError == nil }
        let grid = grid
        lastWriteSerial &+= 1
        let serial = lastWriteSerial
        return finishSave(generation, serial: serial, grid: grid, result: writer.save(grid), reportingFailure: reportingFailure)
    }

    /// How many times `saveInBackground` was called, for the debug script's "hidetwice".
    static var debugBackgroundSaves = 0

    /// `saveNow` with the writing done off the main thread; `done` gets whether it worked.
    func saveInBackground(reportingFailure: Bool = true, done: (@MainActor (Bool) -> Void)? = nil) {
        Self.debugBackgroundSaves += 1
        guard let generation = prepareSave(reportingFailure: reportingFailure) else {
            done?(lastSaveError == nil)
            return
        }
        let grid = grid
        lastWriteSerial &+= 1
        let serial = lastWriteSerial
        writer.saveInBackground(grid) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                // Not inside `done?(…)`: with no `done`, that would skip recording the save.
                let saved = self.finishSave(generation, serial: serial, grid: grid, result: result, reportingFailure: reportingFailure)
                done?(saved)
            }
        }
    }

    /// The generation to save, or nil when there is nothing to write: the grid is unchanged
    /// since the last save, or saving is blocked (which sets `lastSaveError`).
    private func prepareSave(reportingFailure: Bool) -> Int? {
        lastSaveError = nil
        lastSaveFailureDetail = nil
        saveTask?.cancel()
        // Before the first layout, exclusions chosen in the welcome window, actions made from
        // the menu bar and a grid size picked in Settings are still worth keeping, and so is
        // emptying them: the file on disk would otherwise keep the last one.
        let defaultSize = Grid()
        guard hasGridFile || !grid.allApps.isEmpty || !grid.allActions.isEmpty || !grid.removedBundleIDs.isEmpty
                || grid.rows != defaultSize.rows || grid.columns != defaultSize.columns || store.exists else { return nil }
        if savesBlocked {
            guard !store.exists else {
                NSLog("LaunchGrid: not saving over the layout that couldn't be read")
                let detail = savesBlockedDetail ?? String(localized: "LaunchGrid won't replace \(store.url.lastPathComponent), the saved layout it couldn't read. Move that file elsewhere and your changes will be saved.")
                // Not saved, so quitting asks first, as for any other failed save.
                lastSaveError = CocoaError(.fileWriteNoPermission, userInfo: [NSLocalizedDescriptionKey: detail])
                lastSaveFailureDetail = detail
                if reportingFailure { reportSaveFailure(detail) }
                return nil
            }
            savesBlocked = false // moved out of the way since
            savesBlockedDetail = nil
        }
        // A partially loaded grid can have the same generation as the file, even though
        // recovery blocked writing it. Report that block before claiming it is saved.
        if savedGeneration == gridGeneration && store.exists { return nil }
        return gridGeneration
    }

    /// Records how the save of `generation`, the writer's `serial`th write, went; true when it
    /// worked or no longer matters.
    private func finishSave(_ generation: Int, serial: Int, grid saved: Grid,
                            result: LayoutWriter.WriteResult, reportingFailure: Bool) -> Bool {
        // An older completion cannot restore an obsolete backup warning or clear a newer
        // save failure after the writer has already reported a later write.
        guard serial >= lastFinishedWriteSerial else { return true }
        lastFinishedWriteSerial = serial
        // A later save, made at once when quitting, already wrote a newer grid.
        if generation &- savedGeneration < 0 { return true }
        if let error = result.error {
            // A write of this grid or a newer one is queued after it (hiding while a save was
            // under way queues the same grid twice): that one tells how saving went. Or an
            // earlier write already saved this very grid, so the file is up to date.
            if serial != lastWriteSerial || (generation == savedGeneration && store.exists) {
                NSLog("LaunchGrid: a save failed but another covers it: \(error)")
                return true
            }
            NSLog("LaunchGrid: save failed: \(error)")
            lastSaveError = error
            let detail = String(localized: "Changes are kept while LaunchGrid runs, but may be lost when it quits.\n\n\(error.localizedDescription)")
            lastSaveFailureDetail = detail
            if reportingFailure { reportSaveFailure(detail) }
            return false
        }
        savedGeneration = generation
        if !saved.allApps.isEmpty { hasGridFile = true }
        saveFailureReported = false
        if result.backupRefreshed {
            lastBackupFailureDetail = nil
            backupFailureReported = false
        } else if let error = result.backupError {
            NSLog("LaunchGrid: layout saved but backup refresh failed: \(error)")
            lastBackupFailureDetail = String(localized: "Your layout was saved, but its previous-save backup could not be updated. Check the data folder and available disk space.\n\n\(error.localizedDescription)")
            if reportingFailure { reportLastBackupFailure() }
        }
        // Before the first layout nothing is on the grid yet, so nothing is unused either.
        if hasGridFile { onAppPathsInUse(pathsInUse) }
        return true
    }

    /// Shows the layout file in Finder. Before the first layout (or after an unreadable one was
    /// set aside) there is no file to select: the folder itself opens.
    func showDataFolder() {
        if store.exists {
            NSWorkspace.shared.activateFileViewerSelecting([store.url])
        } else {
            let folder = store.url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
    }

    /// Tells the person about the last failed save, if it failed; for a save made with
    /// `reportingFailure: false` while the overlay was still on screen.
    func reportLastSaveFailure() {
        if let detail = lastSaveFailureDetail { reportSaveFailure(detail) }
    }

    /// Called after a hidden save's fade, or before quitting, when a backup warning waited.
    /// `logOnly` writes it to the log instead: a quit by a signal (a script quitting the app)
    /// mustn't wait on an alert when the layout itself was saved.
    func reportLastBackupFailure(forceAlert: Bool = false, logOnly: Bool = false) {
        guard let detail = lastBackupFailureDetail, !backupFailureReported else { return }
        backupFailureReported = true
        if logOnly {
            NSLog("LaunchGrid: %@", detail)
        } else if isShown && !forceAlert {
            showToast(String(localized: "Layout saved, but its backup could not be updated"))
        } else {
            onError(String(localized: "Layout backup could not be updated"), detail)
        }
    }

    /// Paths of the apps on the grid, in its undo and redo history, recently pruned (which
    /// can still return to their slot), and where apps moved to mid-drag, which the grid
    /// follows at the drop but whose bookmarks have moved already.
    var appPathsInUse: Set<String> {
        let now = Date()
        var paths = Set(movesAfterDrag.flatMap(\.values))
        for g in [grid] + historyGrids {
            paths.formUnion(g.allApps.map(\.path))
            let recent = g.recentlyPruned.filter { Reconciler.isRecent($0.prunedAt, now: now) }
            paths.formUnion(recent.map(\.app.path))
        }
        return paths
    }

    /// `appPathsInUse`, and the files actions open, the apps they open them with and their
    /// pictures, in the undo and redo history too: what the sandbox must keep access to.
    var pathsInUse: Set<String> { appPathsInUse.union(actionPathsInUse) }

    /// The files actions open, the apps they open them with and their pictures, in the undo
    /// and redo history too, and those picked in the open action editor but not saved yet.
    /// Unlike the grid's apps, these keep a folder's bookmark when they are inside it: a scan
    /// folder full of grid apps can still be removed.
    var actionPathsInUse: Set<String> {
        var paths = actionEditor?.pickedPaths ?? []
        for g in [grid] + historyGrids {
            for action in g.allActions {
                if case .openFile(let path, let appPath) = action.kind {
                    paths.insert(path)
                    if let appPath { paths.insert(appPath) }
                }
                if case .image(let path) = action.icon { paths.insert(path) }
            }
        }
        return paths
    }

    private func reportSaveFailure(_ detail: String) {
        // An alert would open behind the full-screen overlay and block it.
        if isShown { showToast(String(localized: "Could not save your layout")); return }
        guard !saveFailureReported else { return }
        saveFailureReported = true
        (onSaveFailure ?? onError)(String(localized: "Could not save your layout"), detail)
    }

    // MARK: Catalog

    /// Rescans the application folders off the main thread, then reconciles. A request while
    /// a scan is under way queues one more, and `completion` runs after that one.
    func rescan(completion: (@MainActor () -> Void)? = nil) {
        if scanning {
            rescanQueued = true
            // Behind a scan already overdue, it would wait as long: go ahead with the apps known.
            if scanOverdue { completion?() } else if let completion { queuedCompletions.append(completion) }
            return
        }
        scanning = true
        scanGeneration &+= 1
        let generation = scanGeneration
        let roots = prefs.scanRoots
        let scanner = scanner
        // Apps from elsewhere are checked in the same pass, so reconciling needs no disk access.
        let candidates = outsideCandidates(includingHistory: true)
        // Bookmarks of apps added with Browse, resolved again here for those found gone.
        let inUse = FileAccess.bookmarksInUse
        Task {
            let started = Date()
            let (result, outside, disk, reopened) = await Disk.run(on: .global(qos: .utility)) {
                let result = scanner(roots)
                // Check alternate capitalization too: only the disk can tell a renamed
                // app from a missing, separate copy on a case-sensitive volume.
                let scanned = Set(result.apps.map(\.path))
                let outside = Self.readOutsideApps(candidates.filter { !scanned.contains($0) && result.aliases[$0] == nil })
                let gone = outside.checked.subtracting(outside.existing)
                let reopened = inUse.map { inUse in inUse.bookmarks.filter { gone.contains($0.key) }.compactMapValues(inUse.open) }
                return (result, outside, DiskState.read(roots: roots.map(\.path), unlisted: result.unlisted), reopened)
            }
            NSLog("LaunchGrid: scanned \(result.apps.count) apps in \(String(format: "%.2f", Date().timeIntervalSince(started)))s")
            // Its waiters went ahead already when it was overdue.
            let served = self.scanOverdue
            self.scanOverdue = false
            if !result.unlisted.isEmpty {
                NSLog("LaunchGrid: could not list \(result.unlisted.joined(separator: ", ")); keeping their apps")
            }
            self.scanning = false
            self.catalogScanned(result.apps, outside: outside, unlisted: result.unlisted, aliases: result.aliases, disk: disk,
                                reopened: reopened, hasReadableRoot: result.hasReadableRoot)
            if !served { completion?() }
            if self.rescanQueued {
                self.rescanQueued = false
                let waiting = self.queuedCompletions
                self.queuedCompletions = []
                self.rescan { for done in waiting { done() } }
            }
        }
        // A read that doesn't return (a volume that stopped answering) would hold up what
        // waits for the scan: the welcome window, a file opened at launch. After a while they go
        // ahead with the apps known so far. The scan keeps its place, so no other piles up behind
        // the same stalled read; if it ends, it's taken in and the queued one follows.
        let timeout = scanTimeout
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard let self, self.scanning, self.scanGeneration == generation, !self.scanOverdue else { return }
            NSLog("LaunchGrid: a scan has taken over \(timeout); going ahead without it")
            self.scanOverdue = true
            let waiting = [completion].compactMap { $0 } + self.queuedCompletions
            self.queuedCompletions = []
            for done in waiting { done() }
        }
    }

    /// Takes in a finished scan. `outside` holds what was read of the grid's apps outside the
    /// scan folders; any not covered are read in the background when reconciling. `unlisted` holds the folders
    /// the scan couldn't list, and `aliases` the real paths of apps it found through a symlink.
    /// `outside` and `disk` are what the scan saw of the disk, read now when not given, and
    /// `reopened` the bookmarks of apps found gone, resolved again with them.
    func catalogScanned(_ apps: [InstalledApp], outside: OutsideRead? = nil,
                        unlisted: [String] = [], aliases: [String: String] = [:], disk: DiskState? = nil,
                        reopened: [String: FileAccess.Opened]? = nil, hasReadableRoot: Bool = false) {
        outsideReadGeneration &+= 1
        let apps = apps.filter { !isSelf($0.bundleID) }
        installed = apps
        lastScanHadReadableRoot = hasReadableRoot
        installedByPath = Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        installedFoldedPaths = Set(apps.map { $0.path.lowercased() })
        pathAliases = aliases
        // Until a deferred scan reaches the grid, its new paths still count as possible
        // moves. A second scan during the same drag must not turn them into older copies.
        if drag.active, installedBeforeDrag == nil { installedBeforeDrag = everInstalled }
        installedBefore = installedBeforeDrag ?? everInstalled
        everInstalled.formUnion(apps.map(\.path))
        let outside = outside ?? Self.readOutsideApps(outsideCandidates(includingHistory: true).filter { needsDiskCheck($0) })
        outsideApps = outside.apps
        outsideChecked = outside.checked
        outsideExisting = outside.existing
        // Apps added with Browse that moved since they were read: their bookmarks know where
        // to, so they are followed before reconciling would prune them as gone.
        let absent = outside.checked.subtracting(outside.existing)
        followMovedApps(FileAccess.followVanished(absent, prefs: prefs, reopened: reopened))
        // Reopening a bookmark can restore access to the same path after the disk read
        // above said it was absent. Read that path again with the new access before pruning.
        let regained = Set(absent.filter { FileAccess.isGranted($0) })
        outsideChecked.subtract(regained)
        let disk = disk ?? DiskState.read(roots: prefs.scanRoots.map(\.path), unlisted: unlisted)
        if self.disk != disk { self.disk = disk }
        if unlistedFolders != unlisted { unlistedFolders = unlisted }
        let scanned = Self.pathsToRemember(scanned: apps.map(\.path), previous: prefs.scannedPaths,
                                           unseen: disk.missingRoots + unlisted, hasReadableRoot: hasReadableRoot)
        if prefs.scannedPaths != scanned { prefs.scannedPaths = scanned }
        if !hasScanned { hasScanned = true }
        if let style = buildAfterScan {
            buildAfterScan = nil
            if !hasGridFile { build(style: style, fitToDisplay: true) } else { reconcile() }
        } else if hasGridFile {
            reconcile()
        }
        refreshUpdatedIcons()
    }

    /// The app paths the next launch starts from as installed before. Apps in folders this scan
    /// missed or couldn't list weren't seen but aren't gone, so their earlier entries are kept;
    /// a scan that read no folder keeps them all. Otherwise they'd look newly installed next
    /// launch and could be taken for a moved copy of a deleted app.
    nonisolated static func pathsToRemember(scanned: [String], previous: [String], unseen: [String],
                                            hasReadableRoot: Bool) -> [String] {
        let folders = unseen.map { ($0.hasSuffix("/") ? $0 : $0 + "/").lowercased() }
        let kept = previous.filter { path in
            !hasReadableRoot || folders.contains { path.lowercased().hasPrefix($0) }
        }
        return Array(Set(scanned).union(kept)).sorted()
    }

    /// Paths of grid apps, recently pruned ones, and path-based exclusions. Exclusions
    /// need disk checks too before following a change in capitalization.
    private func outsideCandidates(includingHistory: Bool = false) -> [String] {
        let grids = includingHistory ? [grid] + historyGrids : [grid]
        let recent = grids.flatMap(\.recentlyPruned).filter { Reconciler.isRecent($0.prunedAt, now: Date()) }
        var seen = Set<String>()
        let paths = (grids.flatMap(\.allApps) + recent.map(\.app)).filter { !isSelf($0.bundleID) }.map(\.path)
            + grid.removedBundleIDs.filter { $0.hasPrefix("/") }.sorted()
        return paths.filter { seen.insert($0).inserted }
    }

    /// What was read of apps outside the scan folders.
    struct OutsideRead: Sendable {
        /// The apps found, by path.
        var apps: [String: InstalledApp] = [:]
        /// Every path looked at.
        var checked: Set<String> = []
        /// The paths with something on disk, readable as an app or not.
        var existing: Set<String> = []
    }

    /// Reads the apps at `paths`; those missing or unreadable are left out of `apps`.
    nonisolated static func readOutsideApps(_ paths: [String]) -> OutsideRead {
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        let apps = existing.compactMap { AppScanner.read(appAt: URL(fileURLWithPath: $0)) }
        return OutsideRead(apps: Dictionary(apps.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a }),
                           checked: Set(paths), existing: Set(existing))
    }

    /// Whether something was on disk at `path` when it was last read: a scanned app, or one
    /// outside the scan folders. No disk access, so reconciling can't hang on a stalled volume.
    private var knownToExist: (String) -> Bool {
        let scanned = installedByPath, outside = outsideApps, existing = outsideExisting
        return { scanned[$0] != nil || outside[$0] != nil || existing.contains($0) }
    }

    /// Drops icons of apps updated in place since they were rendered, then reloads them.
    private func refreshUpdatedIcons() {
        let paths = grid.allApps.map(\.path)
        Task {
            let stale = await Disk.run(on: .global(qos: .utility)) { IconProvider.shared.dropStale(paths) }
            guard !stale.isEmpty else { return }
            // Re-render before bumping the generation, so views reload the new icons, not a miss.
            await IconProvider.shared.renderAll(stale)
            self.iconGeneration += 1
        }
    }

    /// "Regenerate Icons": re-renders every icon; `completion` runs once they are all back in the
    /// cache. Views reload them only then, so none shows a placeholder meanwhile.
    func regenerateIcons(completion: (@MainActor () -> Void)? = nil) {
        let paths = grid.allApps.map(\.path)
        Task {
            await IconProvider.shared.regenerate(paths)
            iconGeneration += 1
            completion?()
        }
    }

    /// Whether a scan could have seen an app at `path`. Absence says nothing about apps on
    /// an unmounted volume or under a scan folder that is currently missing or couldn't be listed.
    /// `mountedVolumes`, the names in /Volumes, comes from the last scan when given.
    nonisolated static func isReachable(_ path: String, unreachableFolders: [String], mountedVolumes: Set<String>? = nil) -> Bool {
        if unreachableFolders.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return false }
        return Volume.unmountedVolume(for: path, mounted: mountedVolumes) == nil
    }

    /// Whether a scan could have seen an app at `path`, as of the last scan. A saved app
    /// bookmark without active access leaves its existence unknown too. Never looks at the
    /// disk: when the mounted volumes couldn't be told, apps on any of them keep their tiles.
    private var isReachable: (String) -> Bool {
        let unreachable = unreachableFolders, mounted = disk.mountedVolumes ?? []
        let unresolved = FileAccess.unresolvedAppPaths
        return { !unresolved.contains($0) && Self.isReachable($0, unreachableFolders: unreachable, mountedVolumes: mounted) }
    }

    /// Folders that are there but the last scan couldn't list (privacy controls, a stalled
    /// volume, a lapsed sandbox bookmark), for Settings; a missing scan folder isn't one.
    var unreadableFolders: [String] {
        let unreadable = Set(disk.unreadable)
        return unlistedFolders.filter(unreadable.contains)
    }

    /// Scan folders that were missing at the last scan, for Settings.
    var missingFolders: [String] { disk.missingRoots }

    /// Scan folders missing at the last scan, and folders it couldn't list.
    private var unreachableFolders: [String] {
        disk.missingRoots + unlistedFolders
    }

    /// Merges the catalog into the grid. Not an undo step: it mirrors the disk.
    func reconcile() {
        guard !installed.isEmpty || lastScanHadReadableRoot else { return }
        // A drag's gap and targets are slots among the items on screen: changing them under
        // it would drop in the wrong place, or lose the item dragged. Wait for the drop.
        if drag.active {
            reconcileAfterDrag = true
            return
        }
        // Apps added from outside the scanned folders stay as long as they exist on disk,
        // and recently pruned ones there can still return to their slot. The scan read them;
        // only ones that reached the grid since are read here.
        let candidates = outsideCandidates().filter { needsDiskCheck($0) }
        // Ones that reached the grid since (an undo, an app added with Browse) are read off the
        // main thread; until then they count as out of reach, so they keep their tiles.
        let unchecked = Set(candidates.filter { !outsideChecked.contains($0) })
        readOutsideAppsInBackground(unchecked.subtracting(outsideReading))
        // Alternate capitalization is checked for existence, but must not introduce a
        // second installed copy alongside the scan's spelling.
        let extra = candidates.filter { isOutside($0) }.compactMap { outsideApps[$0] }
        let reachable = isReachable
        // Removed apps can move while only history remembers their identity. Discover
        // those moves before auto-add, so a renamed copy keeps its path-based exclusion.
        let checked = outsideChecked
        let historyMoves = scannedMovesInHistory(installed: installed + extra,
            isReachable: { reachable($0) && (!self.needsDiskCheck($0) || checked.contains($0)) },
            pathExists: knownToExist)
        var g = grid
        g.followMoves(historyMoves)
        let report = Reconciler.reconcile(&g, installed: installed + extra, autoAdd: prefs.autoAddApps,
                                          pruneOnEmpty: lastScanHadReadableRoot,
                                          isReachable: { !unchecked.contains($0) && reachable($0) },
                                          pathExists: knownToExist, aliases: pathAliases,
                                          wasInstalledBefore: installedBefore.contains)
        let old = grid
        // A scan can discover a move or rename without a sandbox bookmark. Carry its
        // confirmed paths into history too, including exclusions in a pending redo.
        let previousPaths = Dictionary((old.allApps + old.recentlyPruned.map(\.app)).map { ($0.id, $0.path) },
                                       uniquingKeysWith: { first, _ in first })
        let moves = Dictionary(g.allApps.compactMap { app -> (String, String)? in
            guard let previous = previousPaths[app.id], previous != app.path else { return nil }
            return (previous, app.path)
        }, uniquingKeysWith: { first, _ in first }).merging(historyMoves) { confirmed, _ in confirmed }
        followMovesInHistory(moves)
        guard g != grid else { return }
        if !report.isEmpty {
            NSLog("LaunchGrid: reconcile added \(report.added), removed \(report.removed), moved \(report.moved), restored \(report.restored)")
        }
        grid = g
        afterChange(from: old)
        noteNewApps(added: report.added, before: old)
        if !report.added.isEmpty || !report.restored.isEmpty {
            IconProvider.shared.prewarm(g.allApps.map(\.path))
        }
    }

    /// Apps auto-add just put on the grid get the new-app dot (not ones returning, nor
    /// ones moved or renamed); paths no longer on the grid lose theirs.
    private func noteNewApps(added: [String], before old: Grid) {
        var paths = prefs.newAppPaths
        if !added.isEmpty {
            let names = Set(added)
            let known = Set(old.allApps.map(\.path) + old.recentlyPruned.map(\.app.path))
            let ids = Set(old.allApps.map(\.id))
            for app in grid.allApps where names.contains(app.name) && !known.contains(app.path) && !ids.contains(app.id) {
                paths.insert(app.path)
            }
        }
        let onGrid = Set(grid.allApps.map(\.path))
        paths = paths.filter(onGrid.contains)
        if paths != prefs.newAppPaths { prefs.newAppPaths = paths }
    }

    /// Whether `app` was auto-added and hasn't been opened yet.
    func isNew(_ app: AppRef) -> Bool { prefs.newAppPaths.contains(app.path) }

    private func readOutsideAppsInBackground(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        outsideReading.formUnion(paths)
        let reader = outsideReader
        let generation = outsideReadGeneration
        Task {
            let read = await Disk.run { reader(Array(paths)) }
            outsideReading.subtract(paths)
            if generation == outsideReadGeneration {
                outsideApps.merge(read.apps) { _, new in new }
                outsideChecked.formUnion(read.checked)
                outsideExisting.formUnion(read.existing)
            }
            // A newer scan may not cover apps added since it started. Reconcile even when
            // discarding this read, so those paths are checked again instead of kept forever.
            if hasGridFile { reconcile() }
        }
    }

    /// Whether the scan leaves this exact path's existence unanswered.
    private func needsDiskCheck(_ path: String) -> Bool {
        installedByPath[path] == nil && pathAliases[path] == nil
    }

    /// Whether `path` could add a copy beyond the scan's paths and alternate spellings.
    private func isOutside(_ path: String) -> Bool {
        needsDiskCheck(path) && !installedFoldedPaths.contains(path.lowercased())
    }

    private func isSelf(_ bundleID: String?) -> Bool {
        bundleID != nil && bundleID == ownBundleID
    }

    var missingApps: [InstalledApp] {
        // As when reconciling, only a path known to be gone can stand for a moved copy.
        // Use the background reads; inspecting a stalled volume here would block the menu.
        let exists = knownToExist, checked = outsideChecked
        return Reconciler.missingApps(in: grid, installed: installed, isReachable: isReachable,
                                     pathExists: { !checked.contains($0) || exists($0) },
                                     wasInstalledBefore: installedBefore.contains)
    }

    /// Installed apps kept off the grid by an exclusion. Not the size of `removedBundleIDs`,
    /// which also remembers apps deleted since, and may hold a bundle ID and a path for one app.
    var excludedApps: [InstalledApp] {
        let onGrid = Set(grid.allApps.map(\.path))
        return installed.filter { grid.isExcluded($0) && !onGrid.contains($0.path) }
    }

    func addApps(_ apps: [InstalledApp]) {
        // Before the first layout, one app saved alone would count as the layout: only include
        // them in the build to come.
        guard hasGridFile else { return chooseApps(include: apps, exclude: []) }
        let installed = self.installed
        let aliases = pathAliases
        let before = grid.allApps.count
        apply { Reconciler.add(apps, to: &$0, installed: installed, aliases: aliases) }
        // Picked with Browse, an app can already be on the grid: say so rather than "Added".
        let added = grid.allApps.count - before
        if added == 0 {
            showToast(apps.count == 1 ? String(localized: "\(apps[0].name) is already on the grid") : String(localized: "These apps are already on the grid"))
        } else {
            showToast(added == 1 && apps.count == 1 ? String(localized: "Added \(apps[0].name)") : String(localized: "Added \(added) apps"))
        }
    }

    func installedApp(for ref: AppRef) -> InstalledApp? {
        installedByPath[ref.path]
    }

    /// Lays out every installed app the user hasn't excluded, and those on the grid from
    /// outside the scan folders (added with Browse), keeping the exclusions. `fitToDisplay`
    /// (the first layout, from the welcome window) sizes the grid for the display instead of
    /// keeping its size.
    /// Lays out every included app from scratch. By colour, the icons are drawn first, as
    /// their colour is read from the drawing: `done` follows the build, at once otherwise.
    func build(style: BuildStyle, fitToDisplay: Bool = false, done: @escaping () -> Void = {}) {
        var seen = Set<String>()
        let apps = (installed + outsideGridApps).filter { !grid.isExcluded($0) && seen.insert($0.path).inserted }
        let size: (rows: Int, columns: Int) = fitToDisplay ? suggestedGridSize : (grid.rows, grid.columns)
        let finish = { [self] in
            var new = GridBuilder.build(from: apps, style: style, rows: size.rows, columns: size.columns,
                                        hue: style == .byColour ? { $0.colourHue } : nil)
            new.removedBundleIDs = grid.removedBundleIDs
            replaceGrid(new, keepingActions: true)
            done()
        }
        guard style == .byColour else { return finish() }
        Task { @MainActor in
            await IconProvider.shared.renderAll(apps.map(\.path).filter { IconProvider.shared.cached($0) == nil })
            finish()
        }
    }

    /// Builds now, or once the first scan has found the installed apps.
    func buildWhenScanned(style: BuildStyle) {
        if hasScanned { build(style: style, fitToDisplay: !hasGridFile) } else { buildAfterScan = style }
    }

    // MARK: Choosing apps

    /// The grid's apps from outside the scan folders, as last read from disk (with their
    /// category), or as the grid knows them when not read yet.
    private var outsideGridApps: [InstalledApp] {
        grid.allApps.filter { isOutside($0.path) }
            .map { outsideApps[$0.path] ?? InstalledApp(bundleID: $0.bundleID, path: $0.path, name: $0.name) }
    }

    /// Apps the user can include or exclude: the installed ones plus any added from elsewhere.
    /// One entry per copy, so Xcode and Xcode-beta are chosen separately.
    var selectableApps: [InstalledApp] {
        var seen = Set<String>()
        return (installed + outsideGridApps)
            .filter { seen.insert($0.path).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Paths of the included apps. Before the first layout that's every app not excluded,
    /// since the build lays them all out; after it, the apps on the grid.
    var includedPaths: Set<String> {
        hasGridFile ? Set(grid.allApps.map(\.path)) : Set(selectableApps.filter { !grid.isExcluded($0) }.map(\.path))
    }

    /// Applies changes from the app chooser. Before the first layout it only records them,
    /// for the build or import that follows.
    func chooseApps(include: [InstalledApp], exclude: [InstalledApp]) {
        guard !include.isEmpty || !exclude.isEmpty else { return }
        let among = selectableApps
        guard hasGridFile else {
            var g = grid
            g.setExcluded(include: include, exclude: exclude, among: among)
            grid = g
            return
        }
        // A tile whose app is gone from a reachable place is the old place of an installed copy.
        // From what the last reads saw, without touching the disk: a path not read yet isn't stale.
        let isReachable = isReachable, exists = knownToExist, checked = outsideChecked
        let isStale: (String) -> Bool = { checked.contains($0) && isReachable($0) && !exists($0) }
        apply { Reconciler.choose(include: include, exclude: exclude, in: &$0, installed: among, isStale: isStale) }
        IconProvider.shared.prewarm(include.map(\.path))
        let toast = switch (include.isEmpty, exclude.isEmpty) {
        case (false, true): String(localized: "\(include.count) included — ⌘Z to undo")
        case (true, false): String(localized: "\(exclude.count) excluded — ⌘Z to undo")
        default: String(localized: "\(include.count) included, \(exclude.count) excluded — ⌘Z to undo")
        }
        showToast(toast, undoable: true)
    }

    // MARK: Derived

    /// Every match, best first. Cached per query and grid: several views and the key
    /// handler read it on each keystroke.
    var allSearchResults: [Search.Match] {
        // Read both through observation so views still track them on a cache hit.
        let q = query, g = grid, u = usageGeneration, panes = prefs.searchSettingsPanes
        if let c = searchCache, c.query == q, c.generation == gridGeneration, c.usage == u, c.panes == panes { return c.results }
        let results = rankedResults(in: g, query: q, panes: panes)
        searchCache = (q, gridGeneration, u, panes, results)
        return results
    }

    /// Search's matches in `grid`, ranked with what's opened most and lately among equals,
    /// then the System Settings panes that match (`SettingsPane.matches`), after everything
    /// in the grid so they never push an app aside.
    private func rankedResults(in grid: Grid, query: String, panes: Bool) -> [Search.Match] {
        let usage = prefs.usage, now = Date()
        let found = Search.results(in: grid.allSearchItems, query: query, usage: { usage.score($0, at: now) })
            + AppCommand.matches(query).map { Search.Match(item: .action($0.action)) }
        guard panes else { return found }
        let matched = SettingsPane.matches(query, in: SettingsPaneCatalog.available)
            .map { Search.Match(item: .action($0.action)) }
        // Among the panes, the ones opened most first; otherwise as matched.
        let ranked = matched.enumerated().sorted { a, b in
            let (ua, ub) = (usage.score(a.element.item, at: now), usage.score(b.element.item, at: now))
            return ua != ub ? ua > ub : a.offset < b.offset
        }.map(\.element)
        return found + ranked
    }

    /// Works out `suggestions` for this show: the items opened most around this time of day,
    /// among those still in the layout (or System Settings panes), when the row is turned on.
    func refreshSuggestions(at date: Date = Date()) {
        guard prefs.showSuggestions else {
            if !suggestions.isEmpty { suggestions = [] }
            if !recents.isEmpty { recents = [] }
            predictedID = nil
            return
        }
        var byKey: [String: GridItem] = [:]
        for item in grid.allSearchItems { if let key = Usage.key(for: item), byKey[key] == nil { byKey[key] = item } }
        for pane in SettingsPaneCatalog.available {
            let item = GridItem.action(pane.action)
            if let key = Usage.key(for: item) { byKey[key] = item }
        }
        let found = prefs.usage.suggestions(at: date, limit: 12).compactMap { byKey[$0] }.prefix(5)
        let ids = found.map(\.id)
        if ids != suggestions.map(\.id) { suggestions = Array(found) }
        // Kept to the grid's own items: a System Settings pane is search's.
        let paneIDs = Set(SettingsPaneCatalog.available.map(\.action.id))
        let latest = prefs.usage.recent(limit: 24).compactMap { byKey[$0] }
            .filter { $0.action.map { !paneIDs.contains($0.id) } ?? true }
        if latest.map(\.id) != recents.map(\.id) { recents = latest }
        // A grid item only: a System Settings pane has no tile to focus.
        let predicted = prefs.usage.prediction(at: date).flatMap { byKey[$0] }
        predictedID = predicted.flatMap { paneIDs.contains($0.id) ? nil : $0.id }
    }

    /// As the grid shows: the keyboard focus on the predicted item (`predictedID`) when it's a
    /// tile on the page shown, so Return opens it. Not over a search, a folder or the tour.
    func focusPrediction() {
        guard query.isEmpty, openFolderID == nil, !editing, tourStep == nil, focusIndex == nil,
              let id = predictedID, let i = currentItems.firstIndex(where: { $0.id == id }) else { return }
        focusIndex = i
    }

    @ObservationIgnored private var answerCache: (query: String, answer: Answer?)?

    /// A sum, a conversion, a time elsewhere, a colour, a date and so on worked out from what was typed (`Answer`),
    /// shown under the search field; Return copies it.
    var searchAnswer: Answer? {
        let q = query
        if let c = answerCache, c.query == q { return c.answer }
        let answer = q.isEmpty ? nil : Answer.answer(for: q)
        answerCache = (q, answer)
        return answer
    }

    /// Copies the answer, from Return or a click on it.
    func copyAnswer() {
        guard let answer = searchAnswer else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(answer.value, forType: .string)
        showToast(String(localized: "Copied \(answer.value)"))
        tourDid(.copiedAnswer)
    }

    /// Where `item` is on disk, for Show in Finder and Quick Look: an app, or the file a File
    /// action opens. None for a folder or another kind of action.
    func fileURL(of item: GridItem) -> URL? {
        switch grid.item(item.id) ?? item {
        case .app(let a): URL(fileURLWithPath: a.path)
        case .action(let a): if case .openFile(let path, _) = a.kind { FileAccess.url(for: path) } else { nil }
        case .folder: nil
        }
    }

    /// Shows `item` in Finder (⌘Return, or its menu), which comes forward as an opened app does.
    func showInFinder(_ item: GridItem) {
        guard let url = fileURL(of: item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        // An app opened behind mustn't cover it.
        onHideForLaunch()
    }

    /// Keeps the grid up while macOS moves the focus to another app for a moment, wired by the overlay.
    @ObservationIgnored var onKeepThroughFocusChange: () -> Void = {}

    /// Opens or closes Quick Look on an item (⌘Y), wired by the overlay.
    @ObservationIgnored var onQuickLook: (URL) -> Void = { _ in }

    /// With nothing found, the actions that take an argument, to run with what was typed:
    /// the most used first, at most three.
    var noResultSuggestions: [Action] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty, allSearchResults.isEmpty else { return [] }
        let usage = prefs.usage
        return grid.allActions
            .filter { $0.kind.takesArgument && !$0.needsReview && unavailableReason($0) == nil }
            .sorted { a, b in
                let (ua, ub) = (usage.score(.action(a)), usage.score(.action(b)))
                if ua != ub { return ua > ub }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(3)
            .map { $0 }
    }

    /// The line under the top hit's name: what it is, where it is and when LaunchGrid last
    /// opened it ("Running · In Writing · Opened 2 hours ago"). Nil with nothing to say.
    func searchContext(_ item: GridItem, now: Date = Date()) -> String? {
        var parts: [String] = []
        switch item {
        case .app(let app):
            if isNew(app) { parts.append(String(localized: "New")) }
            if isRunning(app) { parts.append(String(localized: "Running")) }
        case .folder(let f):
            parts.append(f.actions.isEmpty ? String(localized: "\(f.items.count) apps") : String(localized: "\(f.items.count) items"))
        case .action(let a):
            if SettingsPane.pane(for: a.id) != nil { return String(localized: "System Settings") }
            if AppCommand.command(for: a.id) != nil { return "LaunchGrid" }
            parts.append(ActionEditorModel.KindChoice(a.kind).title)
        }
        if let loc = grid.locate(item.id), loc.folderIndex != nil, let folder = grid.item(at: ItemLocation(page: loc.page, index: loc.index))?.folder {
            parts.append(String(localized: "In \(folder.name)"))
        }
        if let opened = prefs.usage.lastOpened(item) {
            if now.timeIntervalSince(opened) < 60 {
                parts.append(String(localized: "Opened just now"))
            } else {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .full
                let ago = formatter.localizedString(for: min(opened, now), relativeTo: now)
                parts.append(String(localized: "Opened \(ago)"))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var searchPageCount: Int {
        SearchLayout.pageCount(results: allSearchResults.count, grid: grid)
    }

    /// The matches shown on the current search page: the first holds the top hit on a row of
    /// its own (`SearchLayout`), so one row fewer besides it.
    var searchResults: [Search.Match] {
        Array(allSearchResults.dropFirst(SearchLayout.pageStart(searchPage, grid: grid))
            .prefix(SearchLayout.capacity(page: searchPage, grid: grid)))
    }

    func goToSearchPage(_ page: Int) {
        let next = max(0, min(page, searchPageCount - 1))
        guard next != searchPage else { return }
        searchPage = next
        focusIndex = focusIndex.map { min($0, searchResults.count - 1) }
    }

    var openFolder: Folder? { openFolderID.flatMap { grid.folder($0) } }

    /// The folder (and its page) that was open when typing started a search; ending the
    /// search returns to it.
    @ObservationIgnored var folderBeforeSearch: (id: UUID, page: Int)?

    /// Clears the search (Esc, emptying it, a click on the background), reopening the folder
    /// it started in.
    func endSearch() {
        let folder = folderBeforeSearch
        if let folder, grid.folder(folder.id) != nil {
            // Reopen before clearing the query, so its visible selection stays selected.
            // A rescan meanwhile can have moved it to another page number.
            openFolder(folder.id)
            let pages = FolderLayout.pageCount(apps: openFolder?.items.count ?? 0, grid: grid)
            folderPage = min(folder.page, pages - 1)
        }
        query = ""
    }

    var currentItems: [GridItem] {
        grid.pages.indices.contains(currentPage) ? grid.pages[currentPage].items : []
    }

    // MARK: Actions

    func launch(_ app: AppRef) {
        // A SwiftUI tile or an open menu can still hold a ref from before a scan moved it.
        guard let app = grid.item(app.id)?.app else { return }
        recordUse(.app(app))
        if isNew(app) { prefs.newAppPaths.remove(app.path) }
        // Get out of the way at once, as Launchpad does; a slow app can take seconds. Staying
        // up, the grid opens it behind itself and keeps the keyboard, to open more.
        let hides = prefs.hideAfterLaunch
        // A copy on an external volume counts as intentional if it was scanned or added
        // to the layout. An unknown copy may be on a mounted installer disk image.
        let knownPaths = Set(installed.map(\.path) + grid.allApps.map(\.path))
        let excludedPaths = Set(grid.removedBundleIDs.filter { $0.hasPrefix("/") })
        let otherTilePaths = Set(grid.allApps.filter { $0.id != app.id && $0.bundleID == app.bundleID }.map(\.path))
        if hides { prepareFlight(for: app) }
        showOpening(app.id, hides: hides)
        if hides { onHideForLaunch() } else { showLaunching(app.id) }
        Task {
            do {
                let (path, running) = try await Launcher.launch(app, activates: hides,
                                                                 knownPaths: knownPaths, excludedPaths: excludedPaths,
                                                                 otherTilePaths: otherTilePaths)
                if !hides {
                    onLaunchedBehind(running)
                    Task { await self.waitForLaunch(of: app.id, running) }
                }
                // Off the main thread: a stalled volume mustn't hang the app.
                let gone = path == app.path ? false
                    : await Disk.run { !FileManager.default.fileExists(atPath: app.path) }
                if Self.followsLaunch(to: path, of: app, in: grid, isReachable: isReachable, pathExists: { _ in !gone }) {
                    rememberPath(path, of: app.id)
                }
            } catch {
                endLaunching(app.id)
                // Cancelled by the person, e.g. at Gatekeeper's prompt: they know.
                if Launcher.isUserCancel(error) { return }
                // Gone: one outside the scan folders (added with Browse) has no watcher to tell,
                // and would stay until the next periodic scan. Look again now.
                if error is Launcher.NotFound { rescan() }
                if isShown {
                    showToast(String(localized: "Could not open \(app.title): \(error.localizedDescription)"))
                } else {
                    onError(String(localized: "Could not open \(app.title)"), error.localizedDescription)
                }
            }
        }
    }

    /// Each launch ring's start, so an earlier launch's time limit doesn't end a later one's.
    @ObservationIgnored private var launchStarts: [UUID: Date] = [:]
    /// How long a launch ring turns at most, from the click: as long as the Dock bounces an
    /// app. One that never says it has finished (not built on AppKit), or that waits at a
    /// dialog of its own, isn't followed further.
    static let launchRingLimit: Duration = .seconds(10)

    private func showLaunching(_ id: UUID) {
        let start = Date()
        launchStarts[id] = start
        launchingApps.insert(id)
        Task {
            try? await Task.sleep(for: Self.launchRingLimit)
            endLaunching(id, startedAt: start)
        }
    }

    private func endLaunching(_ id: UUID, startedAt start: Date? = nil) {
        guard start == nil || launchStarts[id] == start else { return }
        launchStarts[id] = nil
        launchingApps.remove(id)
    }

    /// Keeps the launch ring on `id` until its app has finished launching (or the time limit).
    private func waitForLaunch(of id: UUID, _ running: NSRunningApplication) async {
        let start = launchStarts[id]
        while !running.isFinishedLaunching, !running.isTerminated, launchStarts[id] == start, start != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        endLaunching(id, startedAt: start)
    }

    /// The running copies `app` stands for, as `isRunning` judges them: the same copy, or any
    /// copy of its app when only one tile has it.
    func runningInstances(of app: AppRef) -> [NSRunningApplication] {
        let shared = (app.bundleID.map { id in grid.allApps.filter { $0.bundleID == id }.count } ?? 0) > 1
        return NSWorkspace.shared.runningApplications.filter { running in
            guard running.activationPolicy == .regular, running.processIdentifier != getpid() else { return false }
            if running.bundleURL?.path == app.path { return true }
            return !shared && app.bundleID != nil && running.bundleIdentifier == app.bundleID
        }
    }

    enum RunningCommand { case hide, quit, forceQuit }

    /// Hides or quits the running app `app` stands for, from its menu or ⌘⌫. An app that asks
    /// to save its documents first does so in front of the grid's place: it hides for that.
    func command(_ command: RunningCommand, _ app: AppRef) {
        let instances = runningInstances(of: app)
        guard !instances.isEmpty else { return }
        // The app quit or hidden may be the one in front: macOS then brings the next one
        // forward, which mustn't take the grid away.
        onKeepThroughFocusChange()
        for running in instances {
            switch command {
            case .hide: running.hide()
            case .quit: running.terminate()
            case .forceQuit: running.forceTerminate()
            }
        }
        switch command {
        case .hide: showToast(String(localized: "Hid \(app.title)"))
        case .quit: showToast(String(localized: "Quitting \(app.title)"))
        case .forceQuit: showToast(String(localized: "Force quit \(app.title)"))
        }
        // Quitting can bring up a "save changes?" sheet, which waits behind the grid: look
        // again shortly, and get out of the way if the app is still there and has come forward.
        guard command == .quit else { return }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if isShown, instances.contains(where: { !$0.isTerminated && $0.isActive }) { onHide() }
        }
    }

    /// Whether launching `app` through its bundle ID, which opened the copy at `launched`,
    /// means the app moved there. Not when another tile already stands for that copy,
    /// when its own path is only out of reach (an unmounted
    /// volume), or when its app is still there and merely failed to open.
    nonisolated static func followsLaunch(
        to launched: String, of app: AppRef, in grid: Grid,
        isReachable: (String) -> Bool,
        pathExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> Bool {
        launched != app.path && isReachable(app.path) && !pathExists(app.path)
            && !grid.allApps.contains { $0.id != app.id && $0.path == launched }
    }

    /// Records where a moved app now lives. Not an undo step: like `reconcile()`, it mirrors the disk.
    func rememberPath(_ path: String, of id: UUID) {
        guard let old = grid.item(id)?.app?.path, old != path else { return }
        // Its bookmark, if added with Browse, follows it too (and may find other moves),
        // resolved off the main thread where the system's calls go.
        let folders = prefs.extraFolders
        guard FileAccess.followsInBackground(old) else {
            followMovedApps(FileAccess.follow(old, prefs: prefs).merging([old: path]) { found, _ in found })
            return noteScanFoldersMoved(from: folders)
        }
        Task {
            let found = await FileAccess.followInBackground(old, prefs: prefs)
            followMovedApps(found.merging([old: path]) { found, _ in found })
            noteScanFoldersMoved(from: folders)
        }
    }

    /// Resolving bookmarks can follow an extra scan folder to its new place too: the watcher
    /// and the scan then move with it.
    private func noteScanFoldersMoved(from folders: [String]) {
        if prefs.extraFolders != folders { onScanFoldersMoved() }
    }

    /// Follows apps that moved, old path to new (as found by their sandbox bookmarks), in the
    /// undo and redo history too: undoing must not bring back a place the app has left. Not an
    /// undo step: it mirrors the disk.
    func followMovedApps(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        // Not under a drag, which may be on the extra page past the last that a change would
        // take the view off: at the drop.
        if drag.active {
            movesAfterDrag.append(moves)
            return
        }
        followMovesInHistory(moves)
        var g = grid
        g.followMoves(moves)
        guard g != grid else { return }
        let old = grid
        grid = g
        afterChange(from: old)
    }

    private func followMovesInHistory(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        // An app that moved away leaves its old path empty. One showing up there later is new
        // (the app renamed back), not a copy that was there beside it all along.
        everInstalled.subtract(moves.keys.filter { installedByPath[$0] == nil })
        for i in undoStack.indices { undoStack[i].followMoves(moves) }
        for i in redoStack.indices { redoStack[i].followMoves(moves) }
    }

    /// Finds moves of apps absent from the live layout using the same copy matching as
    /// reconciliation. Live tiles and pending restorations own their paths; history cannot
    /// redirect one of them or claim its copy. Conflicting historical identities stay put.
    private func scannedMovesInHistory(installed: [InstalledApp], isReachable: (String) -> Bool,
                                       pathExists: (String) -> Bool) -> [String: String] {
        let live = grid.allApps + grid.recentlyPruned.map(\.app)
        let owned = Set(live.map(\.path)).union(live.compactMap { pathAliases[$0.path] })
        var destinations: [String: Set<String>] = [:]
        for snapshot in historyGrids {
            var refreshed = snapshot
            _ = Reconciler.reconcile(&refreshed, installed: installed, autoAdd: false, pruneMissing: false,
                                      isReachable: isReachable, pathExists: pathExists, aliases: pathAliases,
                                      wasInstalledBefore: installedBefore.contains)
            let paths = Dictionary((snapshot.allApps + snapshot.recentlyPruned.map(\.app)).map { ($0.id, $0.path) },
                                   uniquingKeysWith: { first, _ in first })
            for app in refreshed.allApps {
                guard let old = paths[app.id], old != app.path,
                      !owned.contains(old), !owned.contains(app.path) else { continue }
                destinations[old, default: []].insert(app.path)
            }
        }
        return destinations.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    /// A search result clicked (or Return) in edit mode: rather than launching it, as edit mode
    /// never launches, shows it where it is to arrange it. The search clears, the view goes to
    /// its page (its folder open, if it's in one) and keyboard focus lands on it.
    func reveal(_ app: AppRef) { reveal(.app(app)) }

    /// A search-only action has no slot to show, so nothing happens.
    func reveal(_ item: GridItem) {
        guard let loc = grid.locate(item.id) else { return }
        // Revealed in the folder the search started in, that folder's selection stays, as when
        // the search is closed: it's in sight again.
        let folderID = loc.folderIndex.map { _ in grid.pages[loc.page].items[loc.index].id }
        let kept = folderID != nil && folderID == folderBeforeSearch?.id
            ? selection.intersection(grid.folder(folderID!)?.itemIDs ?? []) : []
        query = ""
        selection.formUnion(kept)
        if let fi = loc.folderIndex {
            goToPage(loc.page)
            openFolder(grid.pages[loc.page].items[loc.index].id)
            folderPage = fi / FolderLayout.perPage(grid)
            focusIndex = fi
        } else {
            if openFolderID != nil { openFolderID = nil }
            goToPage(loc.page)
            focusIndex = loc.index
        }
    }

    /// A search result clicked or chosen with Return: launched or run, or in edit mode revealed.
    func activateResult(_ match: Search.Match) {
        if case .action(let a) = match.item, let pane = SettingsPane.pane(for: a.id) { return openPane(pane) }
        if case .action(let a) = match.item, let command = AppCommand.command(for: a.id) { return perform(command) }
        if editing { return reveal(match.item) }
        switch match.item {
        case .app(let a): launch(a)
        case .action(let a): run(a, argument: match.argument)
        case .folder(let f): openFolder(f.id)
        }
    }

    /// Runs an action, with the argument typed after its keyword in search. As launching an
    /// app: the grid gets out of the way first (when set to), and a failure is told in a toast
    /// while it's up, in an alert otherwise. A link that isn't one fails before the grid hides.
    /// Returns the work started, for the tests to wait on.
    @discardableResult
    func run(_ action: Action, argument: String?) -> Task<Void, Never>? {
        // A SwiftUI tile or an open menu can still hold an action from before it was edited.
        guard let action = grid.item(action.id)?.action else { return nil }
        // From a grid file someone opened: it runs once it has been looked at in the editor.
        if action.needsReview {
            onEditAction(action, nil)
            return nil
        }
        let plan: ActionRunner.Plan
        do {
            plan = try ActionRunner.plan(action.kind, argument: argument)
        } catch {
            reportRunFailure(of: action, error)
            return nil
        }
        if case .code(let job) = plan, job.mode == .background {
            // It stays in view while it runs: the tile's badge and a toast say how it went.
            if runningActions[action.id] != nil, !onConfirmRunAgain(action) { return nil }
            recordUse(.action(action))
            showOpening(action.id, hides: false)
            startInBackground(action, job)
            if isShown { celebrate(.action) }
            return nil
        }
        recordUse(.action(action))
        let hides = prefs.hideAfterLaunch
        // Said while the grid stays up to show it, else the next time.
        if isShown && !hides { celebrate(.action) }
        showOpening(action.id, hides: hides)
        if hides { onHideForLaunch() }
        return Task {
            do {
                var plan = plan
                // Its bookmark didn't open at launch (a volume that wasn't connected): try it
                // again now, following the file if it was moved.
                if case .openFile(let path, _) = plan, FileAccess.hasPendingBookmark(path) {
                    let folders = prefs.extraFolders
                    followMovedApps(await FileAccess.restoreInBackground(prefs: prefs))
                    noteScanFoldersMoved(from: folders)
                    if let now = grid.item(action.id)?.action, let again = try? ActionRunner.plan(now.kind, argument: argument) {
                        plan = again
                    }
                }
                let running = try await actionRunner.perform(plan, activates: hides)
                if !hides, let running { onLaunchedBehind(running) }
            } catch {
                if Launcher.isUserCancel(error) { return }
                reportRunFailure(of: action, error)
            }
        }
    }

    /// Does what a LaunchGrid command found by search says. The search stays, for Esc to
    /// come back to once the panel closes.
    func perform(_ command: AppCommand) {
        switch command {
        case .keyboardShortcuts: showingShortcuts = true
        case .springCleaning: showSpringCleaning()
        }
    }

    /// Opens a System Settings pane found by search, as a link action opens its link: the grid
    /// gets out of the way first (when set to), and it counts toward what's opened most.
    func openPane(_ pane: SettingsPane) {
        guard let url = URL(string: pane.url) else { return }
        recordUse(.action(pane.action))
        let hides = prefs.hideAfterLaunch
        showOpening(pane.uuid, hides: hides)
        if hides { onHideForLaunch() }
        NSWorkspace.shared.open(url)
    }

    /// What opening `id` looks like: hiding, its tile zooms toward you as the others recede;
    /// staying up, it pulses.
    func showOpening(_ id: UUID, hides: Bool) {
        guard isShown else { return }
        if hides {
            launchingID = id
        } else {
            launchPulse = (id, launchPulse.count &+ 1)
        }
    }

    /// Notes an open for search's ranking (`Usage`).
    func recordUse(_ item: GridItem) {
        prefs.usage.record(item)
        usageGeneration &+= 1
        noteInUse([item])
    }

    /// Starts a command or script in the background and follows it to its end.
    private func startInBackground(_ action: Action, _ job: CodeJob) {
        let id = action.id
        // `onEnd` always comes in a later main-actor turn, once `start` has returned.
        let started = StartedRun()
        do {
            let run = try actionRunner.start(job) { [weak self] result in
                self?.ended(started.id, of: id, result)
            }
            started.id = run.id
            runningActions[id, default: RunHandle()].runs.append(run)
            if isShown { AccessibilityNotification.Announcement(String(localized: "Running \(action.name)")).post() }
        } catch {
            reportRunFailure(of: action, error)
        }
    }

    /// The run `startInBackground` started, for its end to find.
    private final class StartedRun: @unchecked Sendable {
        var id: UUID?
    }

    private func ended(_ runID: UUID?, of actionID: UUID, _ result: RunResult) {
        if var handle = runningActions[actionID] {
            handle.runs.removeAll { $0.id == runID }
            runningActions[actionID] = handle.runs.isEmpty ? nil : handle
        }
        lastRun[actionID] = result
        let name = grid.item(actionID)?.action?.name ?? String(localized: "the action")
        switch result.ending {
        case .exited(0):
            // Nothing to say once the grid is gone: it did what it was asked.
            if isShown { showToast(String(localized: "\(name) finished")) }
        case .stopped:
            if isShown { showToast(String(localized: "Stopped \(name)")) }
        default:
            if isShown {
                showToast(String(localized: "\(name) failed: \(result.summary)"))
            } else {
                onError(String(localized: "\(name) failed"), result.summary)
            }
        }
    }

    /// Stops an action's background runs (every copy).
    func stopRuns(of actionID: UUID) {
        runningActions[actionID]?.stop()
    }

    /// Stops every background run, as LaunchGrid quits: they aren't left running on their own.
    func stopAllRuns() {
        CodeRun.stopAll(runningActions.values.flatMap(\.runs) + Array(testRuns.values))
    }

    /// Why an action can't run here, said on its tile: a command in the Mac App Store build, or a
    /// script that isn't in the Application Scripts folder.
    func unavailableReason(_ action: Action) -> String? {
        switch action.kind {
        case .shell:
            return ActionRunner.commandsAvailable ? nil : String(localized: "Commands run only in the version of LaunchGrid from its website")
        case .userScript(let fileName, _, let mode):
            if Sandbox.isActive && mode == .terminal { return ActionRunner.Failure.terminalUnavailable.message }
            guard let scriptNames, !scriptNames.contains(fileName) else { return nil }
            return ActionRunner.Failure.scriptNotFound(fileName).message
        default:
            return nil
        }
    }

    /// Looks at the Application Scripts folder again, off the main thread.
    func refreshScripts() async {
        let dir = actionRunner.scriptsDirectory
        let names = await Disk.run { Set(ActionRunner.scripts(in: dir)) }
        if names != scriptNames { scriptNames = names }
    }

    private func reportRunFailure(of action: Action, _ error: Error) {
        if isShown {
            showToast(String(localized: "Could not run \(action.name): \(error.localizedDescription)"))
        } else {
            onError(String(localized: "Could not run \(action.name)"), error.localizedDescription)
        }
    }

    // MARK: Action editing

    /// Opens the editor on a new action, which goes to the first free slot of the page with
    /// `pageID` (the current page when nil).
    func newAction(onPage pageID: UUID? = nil) {
        onEditAction(nil, pageID ?? grid.pages[safe: currentPage]?.id)
    }

    /// Opens the editor on the action with `id`, wherever it is (search-only ones too).
    func editAction(_ id: UUID) {
        guard let action = grid.item(id)?.action else { return }
        onEditAction(action, nil)
    }

    /// Saves what the editor made as one undo step: a new action goes to the first free slot of
    /// the page with `pageID`; an existing one is replaced where it is, or moves between its
    /// page and search-only. One removed while it was being edited comes back as new.
    func saveAction(_ action: Action, pageID: UUID? = nil) {
        let page = pageID.flatMap { id in grid.pages.firstIndex { $0.id == id } }
        apply { $0.addAction(action, page: page) }
    }

    /// Shows an action on the grid (in the first free slot) or keeps it to search only.
    func setShowsOnGrid(_ id: UUID, _ shows: Bool) {
        guard var action = grid.item(id)?.action, action.showsOnGrid != shows else { return }
        action.showsOnGrid = shows
        apply { $0.updateAction(action) }
    }

    /// Runs an action as the editor has it, unsaved, for its Test button: the grid isn't
    /// involved. Returns what went wrong, nil when it ran (or the person cancelled).
    func test(_ action: Action, argument: String?) async -> Error? {
        let started = StartedRun()
        defer { if let id = started.id { testRuns[id] = nil } }
        do {
            let plan = try ActionRunner.plan(action.kind, argument: argument)
            _ = try await actionRunner.perform(plan, activates: true) { [weak self] run in
                started.id = run.id
                self?.testRuns[run.id] = run
            }
            return nil
        } catch {
            return Launcher.isUserCancel(error) ? nil : error
        }
    }

    /// Click / Return on an item.
    func activate(_ item: GridItem) {
        switch item {
        case .app(let a): launch(a)
        case .folder(let f): openFolder(f.id)
        case .action(let a):
            if let pane = SettingsPane.pane(for: a.id) { return openPane(pane) }
            if let command = AppCommand.command(for: a.id) { return perform(command) }
            run(a, argument: nil)
        }
    }

    func openFolder(_ id: UUID) {
        guard grid.folder(id) != nil, let page = grid.locate(id)?.page else { return }
        // An open menu can outlive a scan that moved the folder to another page.
        goToPage(page)
        // Animated by the folder layer (GridRootView), not `withAnimation`: see there.
        folderPage = 0
        focusIndex = nil
        peekFolderID = nil
        openFolderID = id
    }

    /// - Parameter restoringFocus: put keyboard focus back on the folder's cell (Esc).
    func closeFolder(restoringFocus: Bool = false) {
        let cell = restoringFocus ? openFolderID.flatMap { id in currentItems.firstIndex { $0.id == id } } : nil
        // Apps selected inside it would stay selected out of sight, for ⌫ or Group to act on
        // unseen. Not while they're being dragged out of it.
        if !drag.active, let folder = openFolder { selection.subtract(folder.items.map(\.id)) }
        openFolderID = nil // animated by the folder layer, as opening is
        focusIndex = cell
    }

    func goToPage(_ p: Int) {
        let clamped = max(0, min(p, grid.pages.count - 1))
        guard clamped != currentPage else { return }
        withAnimationIfShown { currentPage = clamped }
        clampFocus()
    }

    /// Keeps keyboard focus on an item shown: of the open folder, else of the page.
    func clampFocus() {
        let count = openFolder?.items.count ?? currentItems.count
        // An empty page or folder has nothing to focus, so its own menu (⌃Return) can open.
        focusIndex = count == 0 ? nil : focusIndex.map { min($0, count - 1) }
    }

    /// Keeps keyboard focus on the folder page being shown, in the same slot where there is one,
    /// so Return acts on what is seen and a drop doesn't send the view back to the focus's page.
    func keepFolderFocusOnShownPage() {
        guard let f = openFolder, let i = focusIndex, !f.items.isEmpty else { return }
        let perPage = FolderLayout.perPage(grid)
        if i / perPage != folderPage {
            focusIndex = min(folderPage * perPage + i % perPage, f.items.count - 1)
        }
    }

    func flipPage(_ delta: Int) {
        if !query.isEmpty {
            goToSearchPage(searchPage + delta)
        } else if let f = openFolder {
            let pages = FolderLayout.pageCount(apps: f.items.count, grid: grid)
            let p = max(0, min(folderPage + delta, pages - 1))
            if p == folderPage { return bounce(delta) }
            withAnimationIfShown { folderPage = p }
            keepFolderFocusOnShownPage()
        } else {
            let last = grid.pages.count - 1
            if !drag.active, delta != 0, currentPage + delta < 0 || currentPage + delta > last { return bounce(delta) }
            goToPage(currentPage + delta)
        }
    }

    /// Turning past the first or last page (a key, the wheel): the page gives a little that
    /// way and springs back, so it's clear there's no more. Not mid-swipe, nor with Reduce Motion.
    private func bounce(_ delta: Int) {
        guard isShown, abs(delta) == 1, !bouncing, swipeOffset == 0, folderSwipeOffset == 0,
              let spring = Self.pageAnimation else { return }
        bouncing = true
        let give: CGFloat = delta < 0 ? 26 : -26
        let inFolder = openFolder != nil
        withAnimation(.easeOut(duration: 0.08)) {
            if inFolder { folderSwipeOffset = give } else { swipeOffset = give }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(90))
            guard let self else { return }
            withAnimation(spring) {
                // Only the bounce's own offset: a swipe started meanwhile keeps its own.
                if self.swipeOffset == give { self.swipeOffset = 0 }
                if self.folderSwipeOffset == give { self.folderSwipeOffset = 0 }
            }
            try? await Task.sleep(for: .milliseconds(250))
            self.bouncing = false
        }
        bounceCount += 1
    }

    /// The pager's offset for a swipe of `dx` on a pager `width` wide: at most 0.6 of a page,
    /// and past the first or last page only a little, giving way less the further it goes,
    /// as a scroll view's edge does.
    /// How far the pages (or the open folder's) follow a swipe of `dx`: with some resistance
    /// past either end.
    func swipeOffset(for dx: CGFloat, width: CGFloat) -> CGFloat {
        let width = max(width, 1)
        let (page, count) = openFolder.map { (folderPage, FolderLayout.pageCount(apps: $0.items.count, grid: grid)) }
            ?? (currentPage, grid.pages.count)
        let pastEnd = (dx > 0 && page == 0) || (dx < 0 && page >= count - 1)
        guard pastEnd else { return max(-width * 0.6, min(width * 0.6, dx)) }
        let reach = width * 0.2
        let give = (1 - 1 / (abs(dx) * 0.55 / reach + 1)) * reach
        return dx < 0 ? -give : give
    }

    /// ⌘A: everything shown, in the open folder or on the page, like ⌘-click without entering
    /// edit mode (clicks still open apps). A ⇧-click after it extends
    /// the selection instead of dropping part of an older range.
    func selectAll() {
        selection = Set(openFolder?.items.map(\.id) ?? currentItems.map(\.id))
        shiftRange = []
    }

    func toggleSelection(_ id: UUID) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        selectionAnchor = id
        shiftRange = []
    }

    /// Shift-click: select the range on the current page from the anchor (the item last
    /// clicked), replacing the range the previous shift-click added.
    func extendSelection(to id: UUID) {
        let ids = (openFolder?.items.map(\.id)) ?? currentItems.map(\.id)
        guard let end = ids.firstIndex(of: id) else { return }
        let anchor = selectionAnchor.flatMap { selection.contains($0) ? ids.firstIndex(of: $0) : nil }
        // A new anchor starts a new range. The old page's range stays selected,
        // just like its individually selected items, when selecting across pages.
        if anchor == nil { shiftRange = [] }
        let start = anchor ?? ids.lastIndex { selection.contains($0) } ?? end
        // An anchor on another page (or removed since the last click) is no longer usable.
        // Remember the fallback too, so subsequent ranges can shrink towards it.
        selectionAnchor = ids[start]
        var kept = selection.subtracting(shiftRange)
        let range = Set(ids[min(start, end)...max(start, end)])
        let added = range.subtracting(kept)
        kept.formUnion(range)
        selection = kept
        shiftRange = added
    }

    /// The items an action on `id` applies to: the selection if `id` is part of it. Search
    /// results hide the selection, so there an action applies to `id` alone.
    func targets(for id: UUID) -> [UUID] {
        query.isEmpty && selection.contains(id) ? orderedSelection : [id]
    }

    /// Whether the selection is in view to act on; search results hide it.
    var selectionActionable: Bool { query.isEmpty && !selection.isEmpty }

    /// How many selected items aren't in view: on other pages (a selection can span them).
    var selectionOutOfView: Int {
        let perPage = FolderLayout.perPage(grid)
        let folderApps = openFolder?.items.dropFirst(folderPage * perPage).prefix(perPage).map(\.id) ?? []
        let shown = Set(folderApps + currentItems.map(\.id))
        return selection.subtracting(shown).count
    }

    var orderedSelection: [UUID] {
        // A folder's own apps follow it, so ones selected inside an open folder count too.
        grid.pages.flatMap { $0.items.flatMap { [$0.id] + ($0.folder?.itemIDs ?? []) } }.filter { selection.contains($0) }
    }

    func remove(_ ids: [UUID]) {
        let count = ids.count
        // Named when it's one, so it's clear which went (VoiceOver reads it out too).
        let name = count == 1 ? grid.item(ids[0])?.title : nil
        // A folder takes all it holds with it: say how many, as they leave the grid too.
        let folders = ids.compactMap { grid.item($0)?.folder }
        // Items also selected inside a selected folder are among its members already.
        let inFolders = Set(folders.flatMap(\.itemIDs))
        let loose = ids.filter { grid.item($0)?.folder == nil && !inFolders.contains($0) }.count
        let apps = folders.reduce(loose) { $0 + $1.items.count }
        let withActions = folders.contains { !$0.actions.isEmpty }
        let installed = self.installed
        // The tiles shrink away as the rest close up.
        withAnimation(isShown ? Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.82)) : nil) {
            apply { g in g.removingEmptiedPages { $0.remove(ids, installed: installed) } }
        }
        selection.subtract(ids)
        if !folders.isEmpty {
            showToast(withActions ? String(localized: "Removed \(apps) items — ⌘Z to undo")
                      : String(localized: "Removed \(apps) apps — ⌘Z to undo"), undoable: true)
        } else {
            showToast(count > 1 ? String(localized: "Removed \(count) items — ⌘Z to undo")
                      : name.map { String(localized: "Removed \($0) — ⌘Z to undo") } ?? String(localized: "Removed — ⌘Z to undo"), undoable: true)
        }
    }

    /// Moves to the page at `page`, or a new one past the last.
    func moveToPage(_ ids: [UUID], page: Int) {
        moveToPage(ids, pageID: grid.pages.indices.contains(page) ? grid.pages[page].id : nil)
    }

    /// Moves to the page with `pageID`, or a new one when it's nil. By ID, as a menu holding
    /// it can outlive pages a rescan removes; when that page is gone, nothing moves.
    func moveToPage(_ ids: [UUID], pageID: UUID?) {
        // Nothing left to move (a rescan removed it under an open menu): no blank page either.
        guard ids.contains(where: { grid.locate($0) != nil }) else { return }
        apply { g in
            let page: Int
            if let pageID {
                guard let p = g.pages.firstIndex(where: { $0.id == pageID }) else { return }
                page = p
            } else {
                page = g.addPage()
            }
            let count = g.pages[page].items.filter { !ids.contains($0.id) }.count
            g.removingEmptiedPages { $0.move(ids, toPage: page, at: count) }
        }
        // As with a drop: an unselected item moved alone leaves the selection as it was.
        if !selection.isDisjoint(with: ids) { selection.removeAll() }
    }

    /// Groups the selection into a folder where `anchor` is; without one, where the focused
    /// item is, if selected, else the first selected item on the page shown, so the folder
    /// opens where the person is looking.
    /// Whether `ids` can make a folder: apps, actions and folders on the grid all can.
    /// Search-only actions have no slot, so none of them can.
    func canGroup(_ ids: [UUID]) -> Bool {
        ids.allSatisfy { grid.locate($0) != nil }
    }

    func groupSelection(anchor: UUID? = nil) {
        let ids = orderedSelection
        guard selectionActionable, ids.count > 1, canGroup(ids) else { return }
        let name = GridBuilder.folderName(for: ids.compactMap { grid.item($0)?.app }.map { installedApp(for: $0) })
        let shown = openFolder?.itemIDs ?? currentItems.map(\.id)
        let focused = focusIndex.flatMap { shown.indices.contains($0) ? shown[$0] : nil }
        let onPage = currentItems.flatMap { [$0.id] + ($0.folder?.itemIDs ?? []) }
        let anchor = anchor ?? focused.flatMap { selection.contains($0) ? $0 : nil } ?? onPage.first(where: selection.contains)
        var newID: UUID?
        // Grouping can take the last item off another page; that page goes, as with a drag.
        apply { g in g.removingEmptiedPages { newID = $0.group(ids, name: name, anchor: anchor) } }
        selection.removeAll()
        guard let newID else { return }
        if isShown {
            Sounds.play(.folder)
            celebrate(.folder)
        }
        // Nothing selected on this page: show the folder's page, so it opens over its own.
        if let page = grid.locate(newID)?.page, page != currentPage { goToPage(page) }
        openFolder(newID)
    }

    /// Clears the search and closes the folder, so the page an action changes is the one in
    /// view: the ⋯ menu stays reachable over search results and an open folder.
    private func bringPageForward() {
        query = ""
        if openFolder != nil { closeFolder() }
    }

    func newPage() {
        bringPageForward()
        var index = 0
        apply { index = $0.addPage(after: currentPage) }
        goToPage(index)
    }

    func deleteCurrentPage() {
        bringPageForward()
        let p = currentPage
        apply { $0.deletePage(p) }
        goToPage(p - 1)
    }

    /// A menu can outlive its page, or an auto-add that filled it. Only delete the empty
    /// page the menu offered; a different page must not inherit that action.
    func deleteEmptyPage(_ pageID: UUID) {
        guard grid.pages.count > 1, let page = grid.pages.firstIndex(where: { $0.id == pageID }),
              grid.pages[page].items.isEmpty else { return }
        goToPage(page)
        deleteCurrentPage()
    }

    func sortCurrentPage() {
        guard grid.pages.indices.contains(currentPage) else { return }
        sortPage(grid.pages[currentPage].id)
    }

    /// The page named by an open menu, even if a scan changed its index meanwhile.
    func sortPage(_ pageID: UUID) {
        guard let p = grid.pages.firstIndex(where: { $0.id == pageID }) else { return }
        bringPageForward()
        goToPage(p)
        apply { $0.sortPage(p, folders: prefs.folderPlacement) }
    }

    /// Bumped as a sort lays everything out again: on the page shown, each tile glides to its
    /// new place a moment after the one before it, so the order sweeps across the page.
    private(set) var sortWave = 0

    /// Applies a sort of every page from the first page: with the grid up, the tiles there move
    /// in a wave (`sortWave`), once the page has turned back to the first if it had to. `done`
    /// follows the change (at once, unless it waits for that turn).
    private func sortWithWave(_ change: @escaping (inout Grid) -> Void, done: @escaping (Bool) -> Void) {
        let animate = isShown && !Motion.reduced
        let perform = { [self] in
            let before = gridGeneration
            if animate {
                withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
                    sortWave &+= 1
                    apply(change)
                }
            } else {
                apply(change)
            }
            goToPage(0)
            done(gridGeneration != before)
        }
        guard animate && currentPage != 0 else { return perform() }
        goToPage(0)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            perform()
        }
    }

    func sortEverything() {
        bringPageForward()
        let hadTitles = grid.pages.contains { $0.title != nil }
        sortWithWave({ [folders = prefs.folderPlacement] in $0.sortEverything(folders: folders) }) { [self] _ in
            // Re-flowing makes page titles meaningless, so they go; say so. Every app may have
            // moved: say how to get them back either way.
            showToast(hadTitles ? String(localized: "Sorted; page titles were cleared — ⌘Z to undo")
                      : String(localized: "Sorted everything — ⌘Z to undo"), undoable: true)
        }
    }

    /// Sorts every item by its icon's colour, as a spectrum across the pages: red to purple,
    /// then the grey icons by name. Icons not drawn yet are drawn first, as their colour is
    /// read from the drawing.
    func sortEverythingByColour() {
        Task { @MainActor in
            await drawIconsForColour(grid.pages.flatMap(\.items))
            bringPageForward()
            let hadTitles = grid.pages.contains { $0.title != nil }
            sortWithWave({ [folders = prefs.folderPlacement] in $0.sortEverythingByColour(folders: folders, hue: { $0.colourHue }) }) { [self] changed in
                guard changed else {
                    if tourStep == .sort { advanceTour() }
                    return
                }
                showToast(hadTitles ? String(localized: "Sorted by colour; page titles were cleared — ⌘Z to undo")
                          : String(localized: "Sorted by colour — ⌘Z to undo"), undoable: true)
                tourDid(.sorted)
            }
        }
    }

    private func drawIconsForColour(_ items: [GridItem]) async {
        let paths = items.flatMap { $0.members.compactMap { if case .app(let a) = $0 { a.path } else { nil } } }.filter { IconProvider.shared.cached($0) == nil }
        await IconProvider.shared.renderAll(paths)
    }

    /// What Sort Everything does, for the questions asked before it where the grid is out of view.
    var sortEverythingDetail: String {
        switch prefs.folderPlacement {
        case .first: String(localized: "Apps and folders are sorted by name, folders first, and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        case .last: String(localized: "Apps and folders are sorted by name, folders last, and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        case .mixed: String(localized: "Apps and folders are sorted by name together and fill each page before the next. Folders keep their apps; page titles are cleared. ⌘Z in the grid undoes it.")
        }
    }

    func beginRename(_ id: UUID) {
        guard let item = grid.item(id) else { return }
        let title = switch item {
        case .app: String(localized: "Rename App")
        case .folder: String(localized: "Rename Folder")
        case .action: String(localized: "Rename Action")
        }
        textEdit = TextEditRequest(target: .item(id), title: title, text: item.title)
    }

    func beginPageTitleEdit(_ page: Int) {
        guard grid.pages.indices.contains(page) else { return }
        beginPageTitleEdit(grid.pages[page].id)
    }

    func beginPageTitleEdit(_ pageID: UUID) {
        guard let page = grid.pages.firstIndex(where: { $0.id == pageID }) else { return }
        bringPageForward()
        textEdit = TextEditRequest(target: .pageTitle(pageID), title: String(localized: "Page Title"), text: grid.pages[page].title ?? "")
    }

    func commitTextEdit(_ text: String) {
        guard let edit = textEdit else { return }
        textEdit = nil
        switch edit.target {
        case .item(let id): apply { $0.rename(id, to: text) }
        case .pageTitle(let id):
            // The page may have gone meanwhile (its last app uninstalled): no other takes the title.
            guard let p = grid.pages.firstIndex(where: { $0.id == id }) else { return }
            apply { $0.setPageTitle(p, text) }
        }
    }

    func resize(rows: Int, columns: Int) {
        // Before the first layout only the size is kept, for the build: nothing to undo.
        guard hasGridFile else {
            var g = grid
            g.resize(rows: rows, columns: columns)
            grid = g
            return
        }
        apply { $0.resize(rows: rows, columns: columns) }
    }

    /// While the overlay is hidden (an action from Settings, the menu bar or Finder), the
    /// message waits for the next time it's shown, unless that's a minute or more later.
    func showToast(_ text: String, undoable: Bool = false, sparkles: Bool = false) {
        toast = text
        toastUndoable = undoable
        toastSparkles = sparkles
        toastPostedAt = Date()
        toastTask?.cancel()
        toastTask = nil
        if isShown { scheduleToastDismissal() }
    }

    /// How long a seen toast stays up; tests shorten it.
    @ObservationIgnored var toastDuration: Duration = .seconds(2.5)

    private func scheduleToastDismissal() {
        let duration = toastDuration
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.toast = nil
            self?.toastUndoable = false
            self?.toastTask = nil
        }
    }

    /// Called when the overlay appears.
    /// The icon style the icons on hand were drawn in (`IconProvider.systemStyle`).
    @ObservationIgnored private var iconStyle = IconProvider.systemStyle

    func didShow() {
        refreshSuggestions()
        flightFading = false
        isShown = true
        refreshCleaningDay()
        showCount &+= 1
        tourDidShow()
        focusPrediction()
        // Another icon style chosen since: every icon is drawn again in it. macOS can go on
        // handing out the old style's icons for a few seconds after the switch: again, after that.
        let style = IconProvider.systemStyle
        if style != iconStyle {
            iconStyle = style
            regenerateIcons()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.iconStyle == style else { return }
                self.regenerateIcons()
            }
        }
        prewarmNearbyIcons()
        // Clears itself once the build-in has played (the next show is an ordinary one).
        if introPending {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2))
                self?.introPending = false
            }
        }
        if grid.allActions.contains(where: { if case .userScript = $0.kind { true } else { false } }) {
            Task { await refreshScripts() }
        }
        guard toast != nil, toastTask == nil else { return }
        if Date().timeIntervalSince(toastPostedAt) > 60 {
            toast = nil
            toastUndoable = false
        } else {
            scheduleToastDismissal()
        }
    }

    /// The icons of the page shown and those beside it (folders' too) first, so a page turned
    /// to never shows placeholders; the rest were rendered at launch.
    private func prewarmNearbyIcons() {
        let pages = grid.pages.indices.filter { abs($0 - currentPage) <= 1 }
        IconProvider.shared.prewarm(pages.flatMap { grid.pages[$0].items.flatMap { item -> [String] in
            switch item {
            case .app(let a): [a.path]
            case .folder(let f): f.items.compactMap { if case .app(let a) = $0 { a.path } else { nil } }
            case .action: []
            }
        } })
    }

    /// Resets transient state when the overlay closes.
    func didHide() {
        commandHeld = false
        showingShortcuts = false
        showingSpringCleaning = false
        pinchScale = 1
        endFileDrag()
        launchingID = nil
        launchFlight = nil
        peekFolderID = nil
        launchingApps.removeAll()
        launchStarts.removeAll()
        mouseDown = false
        landing = nil
        introPending = false
        tourTyping?.cancel()
        tourTyping = nil
        query = ""
        openFolderID = nil
        editing = false
        focusIndex = nil
        textEdit = nil
        cancelDrag(reopeningFolder: false)
        swipeOffset = 0
        folderSwipeOffset = 0
    }

    /// Cancels a drag in progress. An edge flip may have moved the view onto the extra
    /// empty page, which goes away with the drag, so the view returns to a real page. A drag
    /// that left an open folder (which closed) puts the folder back, as it was, with
    /// `reopeningFolder`: Esc undoes the whole gesture.
    func cancelDrag(reopeningFolder: Bool = true) {
        let (wasActive, source) = (drag.active, drag.source)
        drag.cancel()
        currentPage = min(currentPage, grid.pages.count - 1)
        clampFocus()
        if reopeningFolder, wasActive, case .folder(let id) = source, openFolderID == nil,
           let loc = grid.locate(id), loc.folderIndex == nil {
            currentPage = loc.page
            openFolderID = id
            // Closing it when the drag left it dropped the focus; it comes back with the folder.
            focusIndex = drag.sourceFolderFocus
            clampFocus()
        }
        // Back on the folder page the drag started from, with keyboard focus on what's shown:
        // the drag may have shown fewer pages, or flipped to another.
        if wasActive, case .folder(let id) = source, openFolderID == id, let folder = openFolder {
            let pages = FolderLayout.pageCount(apps: folder.items.count, grid: grid)
            folderPage = min(drag.sourceFolderPage, max(pages - 1, 0))
            keepFolderFocusOnShownPage()
        }
        dragFinished()
    }

    /// Set when a scan finished mid-drag; `dragFinished()` applies it.
    @ObservationIgnored private var reconcileAfterDrag = false
    /// Paths known before the first scan deferred by this drag. Other refreshes can also
    /// set `reconcileAfterDrag`, so that flag alone doesn't identify a deferred scan.
    @ObservationIgnored private var installedBeforeDrag: Set<String>?
    /// Batches of moves found mid-drag, in order: A → B followed by B → C must reach C.
    /// History waits too, so swaps aren't applied to it both now and at the drop.
    @ObservationIgnored private var movesAfterDrag: [[String: String]] = []

    /// After a drop or a cancelled drag: applies a scan, or moved apps, that came in meanwhile.
    func dragFinished() {
        // Closing the source folder during a drag keeps its selection until the drop.
        // An unselected app can leave other selected apps behind in that now-hidden folder.
        // Cancellation reopens it first, so those selections stay visible and are kept.
        defer { pruneSelection() }
        installedBeforeDrag = nil
        if !movesAfterDrag.isEmpty {
            let moves = movesAfterDrag
            movesAfterDrag = []
            for batch in moves { followMovedApps(batch) }
        }
        guard reconcileAfterDrag else { return }
        reconcileAfterDrag = false
        reconcile()
    }

    /// Bundle IDs and paths of the running apps, from NSWorkspace, for the dots under icons.
    func refreshRunningApps() {
        var set = Set<String>()
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { set.insert(id) }
            if let path = app.bundleURL?.path { set.insert(path) }
        }
        if set != runningApps { runningApps = set }
        // A new app opened some other way (Finder, the Dock) has been seen too.
        let opened = prefs.newAppPaths.filter(set.contains)
        if !opened.isEmpty { prefs.newAppPaths.subtract(opened) }
        noteRunningInUse()
    }

    /// Whether `app` is running: the same copy, or any copy of its app when only one tile has it.
    func isRunning(_ app: AppRef) -> Bool {
        if runningApps.contains(app.path) { return true }
        guard let id = app.bundleID, runningApps.contains(id) else { return false }
        // Xcode and Xcode-beta share an ID: then only the copy's own path says which runs.
        return grid.allApps.filter { $0.bundleID == id }.count < 2
    }

    /// Page and folder transitions; none with Reduce Motion, so nothing slides.
    static var pageAnimation: Animation? {
        Motion.reduced ? nil : .spring(response: 0.32, dampingFraction: 0.86)
    }

    func withAnimationIfShown(_ body: () -> Void) {
        if isShown {
            withAnimation(Self.pageAnimation, body)
        } else {
            body()
        }
    }
}

/// Writes the layout on one serial queue, so saves land in the order they were made: one
/// made at once (when quitting) waits for those under way instead of racing them.
final class LayoutWriter: @unchecked Sendable {
    struct WriteResult: Sendable {
        var error: Error?
        var backupError: Error?
        var backupRefreshed = false
    }
    /// The backup is refreshed at the first save of a run and then at most this often, so a
    /// change to regret (an import, a sort) doesn't reach it with the very next edit.
    static let backupInterval: TimeInterval = 10 * 60

    let store: GridStore
    /// Not private, so tests can line work up between two saves.
    let queue = DispatchQueue(label: "com.sglavoie.launchgrid.save", qos: .utility)
    /// When a save last refreshed the backup; only read and written on `queue`.
    private var lastBackup: Date?
    /// The clock for `backupInterval`, for tests.
    private let now: @Sendable () -> Date

    init(store: GridStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.now = now
    }

    /// Saves now, after any save still under way; reports layout and backup results separately.
    func save(_ grid: Grid) -> WriteResult {
        queue.sync { write(grid) }
    }

    func saveInBackground(_ grid: Grid, done: @escaping @Sendable (WriteResult) -> Void) {
        queue.async { done(self.write(grid)) }
    }

    #if !APP_STORE
    /// Seconds each save waits before writing, so the debug scripts can see one under way.
    private let debugDelay = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_SAVE_DELAY"].flatMap(Double.init)
    #endif

    private func write(_ grid: Grid) -> WriteResult {
        #if !APP_STORE
        if let debugDelay { Thread.sleep(forTimeInterval: debugDelay) }
        #endif
        let refreshBackup = lastBackup.map { now().timeIntervalSince($0) >= Self.backupInterval } ?? true
        do {
            var backupError: Error?
            let refreshed = try store.save(grid, refreshingBackup: refreshBackup, now: now()) { backupError = $0 }
            if refreshed { lastBackup = now() }
            return WriteResult(error: nil, backupError: backupError, backupRefreshed: refreshed)
        } catch {
            return WriteResult(error: error)
        }
    }
}
