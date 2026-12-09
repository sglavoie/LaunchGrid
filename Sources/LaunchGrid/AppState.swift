import AppKit
import Observation
import SwiftUI
import LaunchGridCore

@MainActor @Observable
final class AppState {

    let prefs: Preferences

    @ObservationIgnored let store: GridStore

    // MARK: Model

    var grid: Grid {
        didSet { gridGeneration &+= 1; scheduleSave() }
    }

    /// Bumped on every grid change; keys the search cache without comparing grids.
    @ObservationIgnored var gridGeneration = 0

    /// `gridGeneration` as of the last save (or load), so saving an unchanged grid doesn't
    /// replace the backup of the save before it with a copy of the same one.
    @ObservationIgnored var savedGeneration = 0

    @ObservationIgnored var searchCache: (query: String, generation: Int, usage: Int, panes: Bool, results: [Search.Match])?

    /// Bumped by each open recorded in `prefs.usage`, which search ranks by.
    var usageGeneration = 0

    var installed: [InstalledApp] = []

    @ObservationIgnored var installedByPath: [String: InstalledApp] = [:]

    /// The scan's paths in lower case: the disk ignores case, so a tile at zoom.us.app whose
    /// app is now Zoom.us.app is the scan's app, not one outside the scan folders.
    @ObservationIgnored var installedFoldedPaths: Set<String> = []

    /// Real paths of apps the scan found through a symlink, to the paths it lists them at.
    @ObservationIgnored var pathAliases: [String: String] = [:]

    /// Paths of apps any scan this run (or the last scan of the run before) found, and those
    /// found before the latest scan: a tile whose app is gone doesn't become a copy that was
    /// there beside it all along, the first scan after a launch included.
    @ObservationIgnored var everInstalled: Set<String> = []

    @ObservationIgnored var installedBefore: Set<String> = []

    /// Apps on the grid from outside the scan folders, read off the main thread with each
    /// scan. `outsideChecked` holds every path looked at, found or not, and `outsideExisting`
    /// those with something on disk (an app, or a bundle that couldn't be read).
    @ObservationIgnored var outsideApps: [String: InstalledApp] = [:]

    @ObservationIgnored var outsideChecked: Set<String> = []

    @ObservationIgnored var outsideExisting: Set<String> = []

    /// Paths being read off the main thread for `reconcile()`, which runs again once they are.
    @ObservationIgnored var outsideReading: Set<String> = []

    /// A completed scan replaces the outside-app snapshot and supersedes reads already in flight.
    @ObservationIgnored var outsideReadGeneration = 0

    /// The outside-app read itself; tests can hold a read while a newer scan arrives.
    @ObservationIgnored var outsideReader: @Sendable ([String]) -> OutsideRead = { AppState.readOutsideApps($0) }

    /// Folders the last scan couldn't list (denied, stalled, a lapsed bookmark): their apps
    /// went unseen, not away. Observed, so Settings can point them out.
    var unlistedFolders: [String] = []

    /// What the disk looked like at the last scan, read with it off the main thread: a stalled
    /// volume would otherwise hang reconciling, undo and Settings at each look. Observed, for
    /// Settings' folder warnings.
    var disk = DiskState()

    /// LaunchGrid's own bundle ID: it never belongs on its own grid.
    @ObservationIgnored var ownBundleID = Bundle.main.bundleIdentifier

    var hasGridFile: Bool {
        // Spring cleaning counts from the first layout.
        didSet { if hasGridFile && !oldValue { trackLastUse() } }
    }

    /// Whether a scan has found the installed apps yet: building before then would lay out
    /// none of them, or none with their category.
    var hasScanned = false

    /// An empty scan can remove missing apps only after at least one root was listed.
    @ObservationIgnored var lastScanHadReadableRoot = false

    /// A build asked for before the first scan finished, made once it has.
    @ObservationIgnored var buildAfterScan: BuildStyle?

    /// Set when the saved layout could not be loaded at launch and was moved aside.
    var loadProblem: (message: String, backup: URL)?

    /// Set when an unreadable layout was replaced by the previous save, or entries of it had to
    /// be left out, to tell the person once.
    @ObservationIgnored var recoveryNotice: (title: String, message: String, file: URL)?

    @ObservationIgnored var undoStack: [Grid] = []

    @ObservationIgnored var redoStack: [Grid] = []

    var canUndo = false

    var canRedo = false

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
    var queryCaret = 0

    /// Page of ranked search matches currently shown.
    var searchPage = 0

    var editing = false { didSet { if !editing { selection.removeAll() } } }

    var selection: Set<UUID> = [] {
        didSet { if selection.isEmpty { selectionAnchor = nil; shiftRange = [] } }
    }

    /// Where ⇧-click ranges start: the item last clicked without ⇧.
    @ObservationIgnored var selectionAnchor: UUID?

    /// What the last ⇧-click added; the next one replaces it, as in Finder.
    @ObservationIgnored var shiftRange: Set<UUID> = []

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

    /// The first being marked right now, for the views that make the flourish.
    var celebrating: First?

    /// Bumped with each flourish, so the same one can play again in the tests and debug scripts.
    var celebrationCount = 0

    /// The toast has a sparkle: it tells of a first.
    var toastSparkles = false

    /// The grid's size while a pinch opens or closes it (`OverlayController.pinchChanged`).
    var pinchScale: CGFloat = 1

    /// Where the grid was called from this time, in the overlay's coordinates (the pointer at
    /// the shortcut, a hot corner, the menu-bar icon): its tiles come out of there. Nil: the middle.
    var showOrigin: CGPoint?

    /// What's opened most around this time of day, worked out as the grid shows, for the row
    /// above the first page (`SuggestionsRow`); empty unless that's turned on.
    var suggestions: [GridItem] = []

    /// What was opened last, latest first, for the room left on the last page (`RecentShelf`);
    /// empty unless suggestions are turned on.
    var recents: [GridItem] = []

    /// The one item opened around this time of day far more than anything else
    /// (`Usage.prediction`): shown on the page, the grid comes up with the keyboard focus on
    /// it, so the shortcut and Return open it. Nil unless suggestions are turned on.
    var predictedID: UUID?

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
    @ObservationIgnored var bouncing = false

    /// Bounces so far, for the debug scripts.
    @ObservationIgnored var bounceCount = 0

    /// Bumped when cached icons were dropped, so icon views load them again.
    var iconGeneration = 0

    /// Horizontal offset of the pager while a trackpad swipe is in progress.
    var swipeOffset: CGFloat = 0

    /// The same for the open folder's page.
    var folderSwipeOffset: CGFloat = 0

    var isShown = false

    /// Counts the times the overlay was shown, for what refreshes on each show but not on
    /// hiding (the background picture).
    var showCount = 0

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
    var runningActions: [UUID: RunHandle] = [:]

    /// Background runs the action editor's Test started, by run, until they end: kept here, not
    /// in the editor, so quitting stops them even for a draft never saved or an editor closed
    /// while it waits.
    @ObservationIgnored var testRuns: [UUID: CodeRun] = [:]

    /// How each action's last background run ended, by action. Not saved in the layout.
    var lastRun: [UUID: RunResult] = [:]

    /// The scripts in the Application Scripts folder, looked at each time the grid shows; nil
    /// until then. A script action whose file isn't among them shows as unavailable.
    var scriptNames: Set<String>?

    /// Asked before running another copy of an action that's still running; true runs it.
    @ObservationIgnored var onConfirmRunAgain: (Action) -> Bool = { _ in false }

    /// Shows the last output of an action's run.
    @ObservationIgnored var onShowLastOutput: (Action) -> Void = { _ in }

    @ObservationIgnored var saveTask: Task<Void, Never>?

    @ObservationIgnored var toastTask: Task<Void, Never>?

    @ObservationIgnored var toastPostedAt = Date.distantPast

    @ObservationIgnored var scanning = false

    @ObservationIgnored var rescanQueued = false

    /// Completions waiting for the queued scan: the one under way may predate what they need.
    @ObservationIgnored var queuedCompletions: [@MainActor () -> Void] = []

    /// Bumped by each scan started, so a scan's watchdog knows its own.
    @ObservationIgnored var scanGeneration = 0

    /// Set when the scan under way took too long and what waited for it was let go.
    @ObservationIgnored var scanOverdue = false

    /// How long a scan may take before what waits for it goes ahead without it; tests shorten it.
    @ObservationIgnored var scanTimeout: Duration = .seconds(60)

    /// The scan itself; tests swap in a fake.
    @ObservationIgnored var scanner: @Sendable ([URL]) -> AppScanner.ScanResult = { AppScanner.scanReporting(roots: $0) }

    /// Set when an unreadable layout couldn't be moved aside (or a partly readable one copied
    /// aside): saving would replace it.
    @ObservationIgnored var savesBlocked = false

    /// Why saves are blocked, for when one is tried.
    @ObservationIgnored var savesBlockedDetail: String?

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

    /// Set once a failed save was reported, so a failing disk doesn't alert on every change.
    @ObservationIgnored var saveFailureReported = false

    /// Why the last `saveNow` failed.
    @ObservationIgnored var lastSaveError: Error?

    /// What to tell the person about the last failed save, for `reportLastSaveFailure()`.
    @ObservationIgnored var lastSaveFailureDetail: String?

    /// A failed backup refresh does not mean the current layout failed to save.
    @ObservationIgnored var lastBackupFailureDetail: String?

    @ObservationIgnored var backupFailureReported = false

    /// Writes the saves in order, off the main thread unless one has to be done now.
    @ObservationIgnored lazy var writer = LayoutWriter(store: store)

    /// Counts the writes handed to `writer`, so a write knows whether a later one is queued.
    @ObservationIgnored var lastWriteSerial = 0

    /// Completion tasks can reach the main actor out of order even though disk writes are serial.
    @ObservationIgnored var lastFinishedWriteSerial = 0

    @ObservationIgnored var answerCache: (query: String, answer: Answer?)?

    /// Keeps the grid up while macOS moves the focus to another app for a moment, wired by the overlay.
    @ObservationIgnored var onKeepThroughFocusChange: () -> Void = {}

    /// Opens or closes Quick Look on an item (⌘Y), wired by the overlay.
    @ObservationIgnored var onQuickLook: (URL) -> Void = { _ in }

    /// The folder (and its page) that was open when typing started a search; ending the
    /// search returns to it.
    @ObservationIgnored var folderBeforeSearch: (id: UUID, page: Int)?

    /// Each launch ring's start, so an earlier launch's time limit doesn't end a later one's.
    @ObservationIgnored var launchStarts: [UUID: Date] = [:]

    /// Bumped as a sort lays everything out again: on the page shown, each tile glides to its
    /// new place a moment after the one before it, so the order sweeps across the page.
    var sortWave = 0

    /// How long a seen toast stays up; tests shorten it.
    @ObservationIgnored var toastDuration: Duration = .seconds(2.5)

    /// Called when the overlay appears.
    /// The icon style the icons on hand were drawn in (`IconProvider.systemStyle`).
    @ObservationIgnored var iconStyle = IconProvider.systemStyle

    /// Set when a scan finished mid-drag; `dragFinished()` applies it.
    @ObservationIgnored var reconcileAfterDrag = false

    /// Paths known before the first scan deferred by this drag. Other refreshes can also
    /// set `reconcileAfterDrag`, so that flag alone doesn't identify a deferred scan.
    @ObservationIgnored var installedBeforeDrag: Set<String>?

    /// Batches of moves found mid-drag, in order: A → B followed by B → C must reach C.
    /// History waits too, so swaps aren't applied to it both now and at the drop.
    @ObservationIgnored var movesAfterDrag: [[String: String]] = []
}
