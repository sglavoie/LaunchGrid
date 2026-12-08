import AppKit
import ApplicationServices
import SwiftUI
import CoreServices
import UniformTypeIdentifiers
import LaunchGridCore

// MARK: - Recent documents

/// The documents an app opened lately, as its Dock menu lists them: macOS keeps one list per
/// app (by bundle ID) in the shared file lists, newest first. Read when asked, never kept on
/// disk, never sent anywhere. The Mac App Store build's sandbox can't read those lists, so
/// there it has none.
enum RecentDocuments {
    /// The most a list gives.
    static let limit = 8

    // Guarded by `lock`.
    nonisolated(unsafe) private static var cache: [String: (time: CFTimeInterval, urls: [URL])] = [:]
    private static let lock = NSLock()

    /// The documents the app at `appPath` opened lately that are still there, newest first.
    /// Read again after a few seconds, so a list opened from the grid is current.
    static func urls(forAppAt appPath: String, bundleID: String?) -> [URL] {
        #if APP_STORE
        return []
        #else
        guard let id = (bundleID ?? Bundle(path: appPath)?.bundleIdentifier)?.lowercased() else { return [] }
        let now = CACurrentMediaTime()
        lock.lock()
        if let hit = cache[id], now - hit.time < 5 { lock.unlock(); return hit.urls }
        lock.unlock()
        // The Dock's own list needs Full Disk Access; without it, Spotlight's most recently
        // used files of the kinds the app opens.
        let listed = read(bundleID: id)
        let urls = listed ?? spotlight(appPath: appPath)
        lock.lock(); cache[id] = (now, urls); lock.unlock()
        return urls
        #endif
    }

    /// The list's folder, in the user's Library.
    static var folder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/com.apple.sharedfilelist/com.apple.LSSharedFileList.ApplicationRecentDocuments")
    }

    /// The Dock's list for the app; nil when it can't be read (no Full Disk Access) or the
    /// app has none.
    private static func read(bundleID: String) -> [URL]? {
        // Each macOS names its newest format's file with a higher number.
        for ext in ["sfl4", "sfl3", "sfl2"] {
            let file = folder.appending(path: "\(bundleID).\(ext)")
            guard let data = try? Data(contentsOf: file) else { continue }
            return decode(data)
        }
        return nil
    }

    /// Kinds too broad to say anything about an app ("any file", "any text").
    static let broadTypes: Set<String> = [
        "public.item", "public.data", "public.content", "public.text", "public.composite-content",
        "public.folder", "public.directory", "public.volume", "com.apple.package", "com.apple.bundle",
        "public.executable", "public.unix-executable", "com.apple.application", "com.apple.application-bundle",
        "public.url", "public.file-url", "public.archive", "public.disk-image", "public.source-code",
    ]

    /// The kinds of document the app says it opens or edits, from its Info.plist, without the
    /// broad ones.
    static func documentTypes(appPath: String) -> [String] {
        guard let info = Bundle(path: appPath)?.infoDictionary,
              let docs = info["CFBundleDocumentTypes"] as? [[String: Any]] else { return [] }
        var out: [String] = []
        for doc in docs {
            if (doc["CFBundleTypeRole"] as? String) == "None" || (doc["LSHandlerRank"] as? String) == "None" { continue }
            var types = doc["LSItemContentTypes"] as? [String] ?? []
            if types.isEmpty {
                types = (doc["CFBundleTypeExtensions"] as? [String] ?? []).compactMap { UTType(filenameExtension: $0)?.identifier }
            }
            for t in types where !broadTypes.contains(t.lowercased()) && !out.contains(t) { out.append(t) }
        }
        return out
    }

    /// The files of the app's kinds that were used most lately (in the last two months), newest
    /// first, outside Library folders, packages and hidden folders. Spotlight sorts them by
    /// when they were last opened; LaunchGrid never reads a date itself.
    static func spotlight(appPath: String) -> [URL] {
        let types = documentTypes(appPath: appPath).prefix(40)
        guard !types.isEmpty else { return [] }
        let kinds = types.map { "kMDItemContentTypeTree == \"\($0)\"" }.joined(separator: " || ")
        let text = "(\(kinds)) && kMDItemLastUsedDate >= $time.today(-60)"
        guard let query = MDQueryCreate(kCFAllocatorDefault, text as CFString, nil, [kMDItemLastUsedDate] as CFArray) else { return [] }
        MDQuerySetSortOptionFlagsForAttribute(query, kMDItemLastUsedDate, kMDQueryReverseSortOrderFlag.rawValue)
        MDQuerySetMaxCount(query, 40)
        guard MDQueryExecute(query, CFOptionFlags(kMDQuerySynchronous.rawValue)) else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var out: [URL] = []
        for i in 0..<MDQueryGetResultCount(query) where out.count < limit {
            guard let raw = MDQueryGetResultAtIndex(query, i) else { continue }
            let item = Unmanaged<MDItem>.fromOpaque(raw).takeUnretainedValue()
            guard let path = MDItemCopyAttribute(item, kMDItemPath) as? String,
                  path.hasPrefix(home + "/") || path.hasPrefix("/Volumes/"),
                  !path.hasPrefix(home + "/Library/"), !path.contains("/."), !path.contains(".app/"),
                  !path.contains("/.Trash/") else { continue }
            out.append(URL(fileURLWithPath: path))
        }
        return out
    }

    /// The list's items as file URLs: a keyed archive of a dictionary whose "items" each hold
    /// a bookmark. Missing files, ones in the Trash and ones on volumes not mounted are left
    /// out; resolving never mounts a volume or asks anything.
    static func decode(_ data: Data) -> [URL] {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return [] }
        unarchiver.requiresSecureCoding = false
        defer { unarchiver.finishDecoding() }
        guard let root = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? [String: Any],
              let items = root["items"] as? [Any] else { return [] }
        var out: [URL] = []
        var seen = Set<String>()
        for case let item as [String: Any] in items {
            guard out.count < limit, let bookmark = item["Bookmark"] as? Data else { continue }
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                     relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.isFileURL, !url.path.contains("/.Trash/"), !seen.contains(url.path),
                  FileManager.default.fileExists(atPath: url.path) else { continue }
            seen.insert(url.path)
            out.append(url)
        }
        return out
    }
}

// MARK: - Dock badges

/// The counts apps show on their Dock icons (unread mail, messages, updates), read from the
/// Dock through Accessibility while the grid is up, so the same number shows on the tile.
/// Off until turned on in Settings, which asks for Accessibility; the Mac App Store build's
/// sandbox doesn't allow it.
enum DockBadges {
    /// Whether macOS lets LaunchGrid read other apps' interfaces.
    static var permitted: Bool {
        #if APP_STORE
        return false
        #else
        return AXIsProcessTrusted()
        #endif
    }

    /// Asks macOS for Accessibility, which shows its own prompt the first time.
    static func requestAccess() {
        #if !APP_STORE
        // The value of `kAXTrustedCheckOptionPrompt`, a global Swift 6 won't read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        #endif
    }

    /// Each Dock app's badge text by its bundle's path: "3", "•", "!". Empty without
    /// permission or when the Dock doesn't answer quickly. Call it off the main thread.
    /// Badges a debug script stands in for the Dock's (`badges:` step).
    nonisolated(unsafe) static var debugBadges: [String: String]?

    nonisolated static func read() -> [String: String] {
        #if APP_STORE
        return [:]
        #else
        if let debugBadges { return debugBadges }
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [:] }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        // A Dock that's busy mustn't hold the grid up.
        AXUIElementSetMessagingTimeout(app, 0.3)
        var out: [String: String] = [:]
        for list in children(app) where string(list, kAXRoleAttribute) == kAXListRole {
            for item in children(list) {
                guard let label = string(item, "AXStatusLabel"), !label.isEmpty else { continue }
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(item, kAXURLAttribute as CFString, &value) == .success,
                      let url = value as? URL else { continue }
                out[url.standardizedFileURL.path.trimmingSuffix("/")] = label
            }
        }
        return out
        #endif
    }

    private nonisolated static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private nonisolated static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// What a folder shows for its apps' badges: their sum when they're all numbers, else a dot.
    static func folderLabel(_ labels: [String]) -> String? {
        guard !labels.isEmpty else { return nil }
        let numbers = labels.compactMap { Int($0) }
        return numbers.count == labels.count ? String(numbers.reduce(0, +)) : "•"
    }
}

extension String {
    /// This string without `suffix` at its end, when it ends with it.
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) && count > suffix.count ? String(dropLast(suffix.count)) : self
    }
}

extension AppState {
    /// The Dock's badge for `item`: an app's own, or its apps' together for a folder.
    func dockBadge(_ item: GridItem) -> String? {
        guard prefs.showDockBadges, !dockBadges.isEmpty else { return nil }
        switch item {
        case .app(let a): return dockBadges[Self.badgeKey(a.path)]
        case .folder(let f):
            return DockBadges.folderLabel(f.items.compactMap {
                if case .app(let a) = $0.gridItem { dockBadges[Self.badgeKey(a.path)] } else { nil }
            })
        case .action: return nil
        }
    }

    nonisolated static func badgeKey(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path.trimmingSuffix("/")
    }

    /// Keeps `dockBadges` current while the grid is up: read at once, then every two seconds,
    /// so a message that arrives while it's up shows. Cleared when it hides or is turned off.
    func followDockBadges() async {
        guard isShown, prefs.showDockBadges else {
            if !dockBadges.isEmpty { dockBadges = [:] }
            return
        }
        while !Task.isCancelled, isShown, prefs.showDockBadges {
            let read = await Task.detached(priority: .userInitiated) { DockBadges.read() }.value
            if read != dockBadges { dockBadges = read }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// The recent documents of the app at `path`, when they're shown at all.
    func recentDocuments(of app: AppRef) -> [URL] {
        guard prefs.showRecentDocuments else { return [] }
        return RecentDocuments.urls(forAppAt: app.path, bundleID: app.bundleID)
    }

    /// Opens a recent document with its app, behind the grid when the grid stays up.
    @discardableResult
    func openRecent(_ url: URL, with app: AppRef) -> Task<Void, Never> {
        recordUse(.app(app))
        let hides = prefs.hideAfterLaunch
        if hides { onHide() }
        return Task {
            do {
                let running = try await actionRunner.perform(.openFile(path: url.path, appPath: app.path), activates: hides)
                if !hides, let running { onLaunchedBehind(running) }
            } catch {
                guard !Launcher.isUserCancel(error) else { return }
                let title = String(localized: "Could not open \(url.lastPathComponent)")
                if isShown { showToast("\(title): \(error.localizedDescription)") } else { onError(title, error.localizedDescription) }
            }
        }
    }
}

/// A count from the Dock at an icon's corner, drawn as the Dock draws it: white on red.
struct DockBadgeView: View {
    let text: String
    let iconSize: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let side = min(30, max(14, iconSize * 0.26))
        Text(text.count > 4 ? String(text.prefix(3)) + "…" : text)
            .font(.system(size: side * 0.58, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, side * 0.28)
            .frame(minWidth: side, minHeight: side)
            .background(Capsule().fill(Color(red: 1, green: 0.23, blue: 0.19)))
            .overlay(Capsule().strokeBorder(.white.opacity(contrast == .increased ? 0.9 : 0.25), lineWidth: contrast == .increased ? 1.5 : 0.5))
            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
            // Over the corner of the artwork (0.82 of the icon's frame), as on the Dock.
            .offset(x: side * 0.3 - iconSize * 0.05, y: -side * 0.3 + iconSize * 0.05)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// What an app opened lately, in a row under the search results: up to three documents,
/// each a click (or ⌥⌘ and its number) away from opening with the app.
struct RecentStrip: View {
    @Environment(AppState.self) private var state
    @Environment(\.reduceMotion) private var reduceMotion
    let app: AppRef
    @State private var urls: [URL] = []

    nonisolated static let shown = 3

    var body: some View {
        HStack(spacing: 10) {
            if !urls.isEmpty {
                Text("Recent")
                    .font(.system(size: 12, weight: .semibold))
                    .textCase(.uppercase)
                    .foregroundStyle(.white.opacity(0.7))
                    .modifier(Legible())
                ForEach(Array(urls.enumerated()), id: \.element) { i, url in
                    RecentChip(url: url, number: i + 1) { state.openRecent(url, with: app) }
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.8), value: urls)
        .task(id: app.path) {
            let app = app
            let enabled = state.prefs.showRecentDocuments
            let found = enabled ? await Task.detached(priority: .userInitiated) {
                Array(RecentDocuments.urls(forAppAt: app.path, bundleID: app.bundleID).prefix(Self.shown))
            }.value : []
            guard !Task.isCancelled else { return }
            urls = found
            state.shownRecents = found.isEmpty ? nil : (app.path, found)
        }
        .onDisappear { state.shownRecents = nil }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Recent documents of \(app.title)")
    }
}

private struct RecentChip: View {
    @Environment(AppState.self) private var state
    let url: URL
    let number: Int
    let open: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 7) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 20, height: 20)
                Text(FileManager.default.displayName(atPath: url.path))
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 220)
                    // As wide as the name, up to that.
                    .fixedSize(horizontal: true, vertical: false)
                if state.commandHeld {
                    KeyBadge(text: "⌥⌘\(number)")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(.black.opacity(hovered ? 0.05 : 0.14), in: Capsule())
            .glassSurface(Capsule(), clear: true)
            .scaleEffect(hovered ? 1.04 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: hovered)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(url.path)
        .accessibilityLabel(FileManager.default.displayName(atPath: url.path))
        .accessibilityHint("Opens it with the app")
    }
}
