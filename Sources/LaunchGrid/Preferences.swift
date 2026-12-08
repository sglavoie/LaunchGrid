import AppKit
import Carbon.HIToolbox
import Observation
import LaunchGridCore

enum WindowMode: String, CaseIterable, Identifiable {
    case fullScreen, behindDock, window
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fullScreen: String(localized: "Full Screen")
        case .behindDock: String(localized: "Full Screen with Dock")
        case .window: String(localized: "Window")
        }
    }
}

enum BackgroundStyle: String, CaseIterable, Identifiable {
    case material, wallpaper, glass, solid, image
    var id: String { rawValue }
    var label: String {
        switch self {
        case .material: String(localized: "Blurred Desktop")
        case .wallpaper: String(localized: "Wallpaper")
        case .glass: String(localized: "Liquid Glass")
        case .solid: String(localized: "Solid Colour")
        case .image: String(localized: "Custom Image")
        }
    }
}

/// The screen corner the pointer opens the grid from, if any.
enum HotCorner: String, CaseIterable, Identifiable {
    case none, topLeft, topRight, bottomLeft, bottomRight
    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: String(localized: "None")
        case .topLeft: String(localized: "Top Left")
        case .topRight: String(localized: "Top Right")
        case .bottomLeft: String(localized: "Bottom Left")
        case .bottomRight: String(localized: "Bottom Right")
        }
    }
}

enum MenuBarIconStyle: String, CaseIterable, Identifiable {
    case monochrome, colour
    var id: String { rawValue }
    var label: String {
        switch self {
        case .monochrome: String(localized: "Monochrome")
        case .colour: String(localized: "Colour")
        }
    }
}

/// How much the interface moves, for code with no view environment to ask. The system's Reduce
/// Motion keeps fades but drops sliding and zooming; LaunchGrid's own setting drops the fades too,
/// so everything changes at once.
@MainActor
enum Motion {
    /// LaunchGrid's Reduce Motion setting (`Preferences.reduceMotion`).
    static var snappy = false
    /// No sliding or zooming: either setting.
    static var reduced: Bool { snappy || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// A fade of `duration`, or none with LaunchGrid's setting.
    static func fade(_ duration: TimeInterval) -> TimeInterval { snappy ? 0 : duration }
}

/// User settings, persisted in UserDefaults. Grid size lives in the grid itself.
@MainActor @Observable
final class Preferences {
    /// `just scratch` (LAUNCHGRID_DATA_DIR set): a development copy that keeps its own layout
    /// and settings and leaves the installed app's alone.
    nonisolated static let isScratch = ProcessInfo.processInfo.environment["LAUNCHGRID_DATA_DIR"] != nil

    /// The app's settings domain, or the scratch one.
    static var appDefaults: UserDefaults {
        #if !APP_STORE
        // UI regression runs get a fresh domain, without changing an interactive scratch copy.
        if isScratch, let suite = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DEFAULTS"],
           suite.hasPrefix("com.sglavoie.launchgrid.uitest.") {
            return UserDefaults(suiteName: suite)!
        }
        #endif
        return isScratch ? UserDefaults(suiteName: "com.sglavoie.launchgrid.scratch") ?? .standard : .standard
    }

    @ObservationIgnored private let d: UserDefaults

    var hotkeyKeyCode: UInt32 { didSet { d.set(Int(hotkeyKeyCode), forKey: "hotkeyKeyCode") } }
    var hotkeyModifiers: UInt32 { didSet { d.set(Int(hotkeyModifiers), forKey: "hotkeyModifiers") } }
    var hotkeyEnabled: Bool { didSet { d.set(hotkeyEnabled, forKey: "hotkeyEnabled") } }
    /// The shortcut whose failure at launch was answered with Not Now ("keyCode:modifiers"):
    /// not asked about again at each login. Settings still points it out.
    var hotkeyWarningDismissed: String? { didSet { d.set(hotkeyWarningDismissed, forKey: "hotkeyWarningDismissed") } }
    var windowMode: WindowMode { didSet { d.set(windowMode.rawValue, forKey: "windowMode") } }
    var background: BackgroundStyle { didSet { d.set(background.rawValue, forKey: "background") } }
    var solidColorHex: String { didSet { d.set(solidColorHex, forKey: "solidColorHex") } }
    /// Strength of the darkening tint, or for solid backgrounds of the colour's transparency
    /// (`Background.solidOpacity` turns it into an opacity).
    var backgroundOpacity: Double { didSet { d.set(backgroundOpacity, forKey: "backgroundOpacity") } }
    var blurRadius: Double { didSet { d.set(blurRadius, forKey: "blurRadius") } }
    var customImagePath: String? { didSet { d.set(customImagePath, forKey: "customImagePath") } }
    var showInDock: Bool { didSet { d.set(showInDock, forKey: "showInDock") } }
    var showInMenuBar: Bool { didSet { d.set(showInMenuBar, forKey: "showInMenuBar") } }
    var menuBarIconStyle: MenuBarIconStyle { didSet { d.set(menuBarIconStyle.rawValue, forKey: "menuBarIconStyle") } }
    var autoAddApps: Bool { didSet { d.set(autoAddApps, forKey: "autoAddApps") } }
    var hideAfterLaunch: Bool { didSet { d.set(hideAfterLaunch, forKey: "hideAfterLaunch") } }
    var hideOnEmptyClick: Bool { didSet { d.set(hideOnEmptyClick, forKey: "hideOnEmptyClick") } }
    /// Hide when switching to another Space, as Launchpad does, rather than follow along.
    var hideOnSpaceChange: Bool { didSet { d.set(hideOnSpaceChange, forKey: "hideOnSpaceChange") } }
    var iconScale: Double { didSet { d.set(iconScale, forKey: "iconScale") } }
    var showLabels: Bool { didSet { d.set(showLabels, forKey: "showLabels") } }
    /// A dot under apps that are running, as in the Dock.
    var showRunningIndicator: Bool { didSet { d.set(showRunningIndicator, forKey: "showRunningIndicator") } }
    /// No effects at all: no sliding, zooming or fading, whatever the system's Reduce Motion
    /// says (`Motion`).
    var reduceMotion: Bool { didSet { d.set(reduceMotion, forKey: "reduceMotion"); Motion.snappy = reduceMotion } }
    /// Soft sounds as the grid shows, a page turns, a folder forms and an icon lands (`Sounds`).
    var playSounds: Bool { didSet { d.set(playSounds, forKey: "playSounds"); Sounds.enabled = playSounds } }
    /// The glass floating over the grid (search field, buttons, folders, messages) takes on the
    /// background's own colour: the wallpaper's, the picture's or the solid colour's.
    var tintFromBackground: Bool { didSet { d.set(tintFromBackground, forKey: "tintFromBackground") } }
    /// Apps added on their own since they were installed (auto-add), by path, not opened yet:
    /// a blue dot beside their names, as Launchpad shows, until they're first opened.
    var newAppPaths: Set<String> { didSet { d.set(newAppPaths.sorted(), forKey: "newAppPaths") } }
    /// A trackpad pinch opens the grid (`GestureWatcher`); spreading on the grid closes it.
    var pinchToOpen: Bool { didSet { d.set(pinchToOpen, forKey: "pinchToOpen") } }
    var hotCorner: HotCorner { didSet { d.set(hotCorner.rawValue, forKey: "hotCorner") } }
    /// The tips already taken (`AppState.Tip`).
    var tipsSeen: Set<String> { didSet { d.set(tipsSeen.sorted(), forKey: "tipsSeen") } }
    /// The firsts already marked with a flourish (`AppState.First`): each is marked once.
    var firstsSeen: Set<String> { didSet { d.set(firstsSeen.sorted(), forKey: "firstsSeen") } }
    /// How often and how recently each item was opened, which search ranks by. Only LaunchGrid's
    /// own record of what it opened; nothing observes it.
    @ObservationIgnored var usage: Usage {
        didSet {
            d.set(usage.propertyList, forKey: "usage")
            d.set(usage.hoursPropertyList, forKey: "usageHours")
        }
    }
    /// When each item on the grid was last in use (opened here, or seen running), for spring
    /// cleaning. Only what LaunchGrid saw happen.
    var lastUse: LastUse { didSet { d.set(lastUse.propertyList, forKey: "lastUse") } }
    /// When LaunchGrid began counting what's in use, the first time it ran with spring cleaning.
    var lastUseSince: Date { didSet { d.set(lastUseSince.timeIntervalSinceReferenceDate, forKey: "lastUseSince") } }
    /// Items kept out of spring cleaning (`Usage.key(for:)`): never offered, never faded.
    var keptFromCleaning: Set<String> { didSet { d.set(keptFromCleaning.sorted(), forKey: "keptFromCleaning") } }
    /// How long something goes unused before spring cleaning offers it.
    var cleaningPeriod: SpringCleaning.Period { didSet { d.set(cleaningPeriod.rawValue, forKey: "cleaningPeriod") } }
    /// Tiles not used for a while slowly lose their colour (`SpringCleaning.fade`).
    var fadeUnused: Bool { didSet { d.set(fadeUnused, forKey: "fadeUnused") } }
    /// System Settings panes ("Bluetooth", "Displays") found by search, after the grid's items.
    var searchSettingsPanes: Bool { didSet { d.set(searchSettingsPanes, forKey: "searchSettingsPanes") } }
    /// A row of the apps opened most around this time of day, above the first page.
    var showSuggestions: Bool { didSet { d.set(showSuggestions, forKey: "showSuggestions") } }
    /// The documents an app opened lately, under it in search and in its menu (`RecentDocuments`).
    var showRecentDocuments: Bool { didSet { d.set(showRecentDocuments, forKey: "showRecentDocuments") } }
    /// The counts apps show on their Dock icons, on their tiles too (`DockBadges`); asks for
    /// Accessibility, so off until turned on.
    var showDockBadges: Bool { didSet { d.set(showDockBadges, forKey: "showDockBadges") } }
    var folderPlacement: FolderPlacement { didSet { d.set(folderPlacement.rawValue, forKey: "folderPlacement") } }
    var extraFolders: [String] { didSet { d.set(extraFolders, forKey: "extraFolders") } }
    /// The paths of the apps the latest scan found, so the first scan after a launch knows which
    /// copies were there before it. Not a setting anyone sees, so nothing observes it.
    @ObservationIgnored var scannedPaths: [String] { didSet { d.set(scannedPaths, forKey: "scannedPaths") } }
    /// The app commands set to run in a terminal open in; nil for Terminal.
    var terminalAppPath: String? { didSet { d.set(terminalAppPath, forKey: "terminalAppPath") } }
    /// Window-mode frames keyed by screen (name + display ID).
    var windowFrames: [String: String] { didSet { d.set(windowFrames, forKey: "windowFrames"); Self.windowFrameWrites += 1 } }
    /// How many times the window frames were written, for the debug scripts.
    nonisolated(unsafe) static var windowFrameWrites = 0

    /// - Parameter defaults: where settings are read and written; tests pass a throwaway suite.
    init(defaults: UserDefaults = Preferences.appDefaults) {
        d = defaults
        d.register(defaults: [
            "hotkeyKeyCode": kVK_Space,
            "hotkeyModifiers": optionKey,
            "hotkeyEnabled": true,
            "windowMode": WindowMode.fullScreen.rawValue,
            "background": BackgroundStyle.material.rawValue,
            "solidColorHex": "#1E2230",
            "backgroundOpacity": 0.25,
            "blurRadius": 30.0,
            "showInDock": false,
            "showInMenuBar": true,
            "menuBarIconStyle": MenuBarIconStyle.monochrome.rawValue,
            "autoAddApps": true,
            "hideAfterLaunch": true,
            "hideOnEmptyClick": true,
            "hideOnSpaceChange": false,
            "iconScale": 1.0,
            "showLabels": true,
            "searchSettingsPanes": true,
            "showSuggestions": true,
            "showRecentDocuments": true,
            "showDockBadges": false,
            "showRunningIndicator": true,
            "reduceMotion": false,
            "playSounds": false,
            "tintFromBackground": true,
            "folderPlacement": FolderPlacement.first.rawValue,
            "cleaningPeriod": SpringCleaning.Period.threeMonths.rawValue,
            "fadeUnused": true,
        ])
        // Keyboard translation takes a 16-bit key code. A hand-edited value outside that
        // range must not reach the shortcut label's narrowing conversion.
        hotkeyKeyCode = UInt16(exactly: d.integer(forKey: "hotkeyKeyCode")).map(UInt32.init) ?? UInt32(kVK_Space)
        hotkeyModifiers = UInt32(exactly: d.integer(forKey: "hotkeyModifiers")) ?? UInt32(optionKey)
        hotkeyEnabled = d.bool(forKey: "hotkeyEnabled")
        hotkeyWarningDismissed = d.string(forKey: "hotkeyWarningDismissed")
        windowMode = WindowMode(rawValue: d.string(forKey: "windowMode") ?? "") ?? .fullScreen
        background = BackgroundStyle(rawValue: d.string(forKey: "background") ?? "") ?? .material
        solidColorHex = d.string(forKey: "solidColorHex") ?? "#1E2230"
        backgroundOpacity = Self.appearanceValue(d.double(forKey: "backgroundOpacity"), in: 0...0.9, fallback: 0.25)
        blurRadius = Self.appearanceValue(d.double(forKey: "blurRadius"), in: 0...60, fallback: 30)
        customImagePath = d.string(forKey: "customImagePath")
        showInDock = d.bool(forKey: "showInDock")
        showInMenuBar = d.bool(forKey: "showInMenuBar")
        menuBarIconStyle = MenuBarIconStyle(rawValue: d.string(forKey: "menuBarIconStyle") ?? "") ?? .monochrome
        autoAddApps = d.bool(forKey: "autoAddApps")
        hideAfterLaunch = d.bool(forKey: "hideAfterLaunch")
        hideOnEmptyClick = d.bool(forKey: "hideOnEmptyClick")
        hideOnSpaceChange = d.bool(forKey: "hideOnSpaceChange")
        iconScale = Self.appearanceValue(d.double(forKey: "iconScale"), in: 0.6...1.4, fallback: 1)
        showLabels = d.bool(forKey: "showLabels")
        showRunningIndicator = d.bool(forKey: "showRunningIndicator")
        reduceMotion = d.bool(forKey: "reduceMotion")
        Motion.snappy = d.bool(forKey: "reduceMotion")
        playSounds = d.bool(forKey: "playSounds")
        Sounds.enabled = d.bool(forKey: "playSounds")
        tintFromBackground = d.bool(forKey: "tintFromBackground")
        newAppPaths = Set(d.stringArray(forKey: "newAppPaths") ?? [])
        tipsSeen = Set(d.stringArray(forKey: "tipsSeen") ?? [])
        firstsSeen = Set(d.stringArray(forKey: "firstsSeen") ?? [])
        pinchToOpen = d.bool(forKey: "pinchToOpen")
        hotCorner = HotCorner(rawValue: d.string(forKey: "hotCorner") ?? "") ?? .none
        usage = Usage(propertyList: d.dictionary(forKey: "usage"), hours: d.dictionary(forKey: "usageHours"))
        lastUse = LastUse(propertyList: d.dictionary(forKey: "lastUse"))
        let since = (d.object(forKey: "lastUseSince") as? Double).flatMap { $0.isFinite ? $0 : nil }
        // The first run that counts writes when counting began.
        if since == nil { d.set(Date().timeIntervalSinceReferenceDate, forKey: "lastUseSince") }
        lastUseSince = Date(timeIntervalSinceReferenceDate: since ?? d.double(forKey: "lastUseSince"))
        keptFromCleaning = Set(d.stringArray(forKey: "keptFromCleaning") ?? [])
        cleaningPeriod = SpringCleaning.Period(rawValue: d.string(forKey: "cleaningPeriod") ?? "") ?? .threeMonths
        fadeUnused = d.bool(forKey: "fadeUnused")
        searchSettingsPanes = d.bool(forKey: "searchSettingsPanes")
        showSuggestions = d.bool(forKey: "showSuggestions")
        showRecentDocuments = d.bool(forKey: "showRecentDocuments")
        showDockBadges = d.bool(forKey: "showDockBadges")
        folderPlacement = FolderPlacement(rawValue: d.string(forKey: "folderPlacement") ?? "") ?? .first
        extraFolders = d.stringArray(forKey: "extraFolders") ?? []
        scannedPaths = d.stringArray(forKey: "scannedPaths") ?? []
        terminalAppPath = d.string(forKey: "terminalAppPath").flatMap { $0.isEmpty ? nil : $0 }
        windowFrames = (d.dictionary(forKey: "windowFrames") as? [String: String]) ?? [:]
        if !showInDock && !showInMenuBar { showInMenuBar = true }
    }

    private static func appearanceValue(_ value: Double, in range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// Older layouts kept the attic in defaults. Only carry it over if the folder belongs to this layout.
    func legacyAtticID(for grid: Grid) -> UUID? {
        guard grid.atticFolderID == nil, let id = d.string(forKey: "atticFolderID").flatMap(UUID.init(uuidString:)),
              grid.folder(id) != nil || grid.recentlyPruned.contains(where: { $0.folderID == id }) else { return nil }
        return id
    }

    /// The shortcut, as `hotkeyWarningDismissed` keeps it.
    var hotkeyID: String { "\(hotkeyKeyCode):\(hotkeyModifiers)" }

    /// The terminal app chosen, when it's still there.
    var terminalApp: URL? {
        guard let terminalAppPath, FileManager.default.fileExists(atPath: terminalAppPath) else { return nil }
        return URL(fileURLWithPath: terminalAppPath)
    }

    var scanRoots: [URL] {
        AppScanner.defaultRoots + extraFolders.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    var solidColor: NSColor {
        get { NSColor(hex: solidColorHex) ?? .black }
        // A colour with no sRGB value (a pattern from the colour panel) leaves the setting as it was.
        set { if let hex = newValue.hexString { solidColorHex = hex } }
    }
}

extension NSColor {
    convenience init?(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                  blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    /// WCAG relative luminance, 0 (black) to 1 (white).
    var luminance: Double {
        guard let c = usingColorSpace(.sRGB) else { return 0 }
        func linear(_ v: CGFloat) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(c.redComponent) + 0.7152 * linear(c.greenComponent) + 0.0722 * linear(c.blueComponent)
    }

    /// Nil for a colour with no sRGB value, such as a pattern, whose components can't be read.
    var hexString: String? {
        guard let c = usingColorSpace(.sRGB) else { return nil }
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)),
                      Int(round(c.blueComponent * 255)))
    }
}
