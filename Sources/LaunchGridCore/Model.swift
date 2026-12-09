import Foundation

/// The whole layout. A value type, so any state can be snapshotted for undo/redo.
public struct Grid: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int = Grid.currentVersion
    /// Setup was completed, even if the user later removes every app. False also covers
    /// older files, whose apps or restoration records identify an existing layout.
    public var hasCreatedLayout = false
    /// At least 1, so `capacity` is never 0. Change through `resize(rows:columns:)`.
    public internal(set) var rows: Int { didSet { rows = max(1, rows) } }
    public internal(set) var columns: Int { didSet { columns = max(1, columns) } }
    public var pages: [Page]
    /// The folder Spring Cleaning puts items away in, even after it is renamed.
    public var atticFolderID: UUID?
    /// Apps the user removed; the reconciler never re-adds these automatically. Holds bundle
    /// IDs (every copy) and, for a copy sharing its bundle ID with another, its path.
    public var removedBundleIDs: Set<String> = []
    /// Apps the reconciler pruned lately, so one that comes back (an updater deletes, then
    /// re-copies the bundle) returns to its old slot instead of the end of the grid.
    public var recentlyPruned: [PrunedApp] = []
    /// Search-only actions (`showsOnGrid == false`): kept in the layout, but on no page.
    public var hiddenActions: [Action] = []

    public init(rows: Int = 5, columns: Int = 7, pages: [Page] = [Page()], removedBundleIDs: Set<String> = [],
                recentlyPruned: [PrunedApp] = [], hiddenActions: [Action] = []) {
        self.rows = max(1, rows)
        self.columns = max(1, columns)
        self.pages = pages.isEmpty ? [Page()] : pages
        self.removedBundleIDs = removedBundleIDs
        self.recentlyPruned = recentlyPruned
        self.hiddenActions = hiddenActions
    }

    public var capacity: Int { rows * columns }
}

public struct Page: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String?
    public var items: [GridItem]

    public init(id: UUID = UUID(), title: String? = nil, items: [GridItem] = []) {
        self.id = id
        self.title = title
        self.items = items
    }
}

public enum GridItem: Equatable, Identifiable, Sendable {
    case app(AppRef)
    case folder(Folder)
    case action(Action)

    public var id: UUID {
        switch self {
        case .app(let a): a.id
        case .folder(let f): f.id
        case .action(let a): a.id
        }
    }

    public var app: AppRef? {
        if case .app(let a) = self { return a }
        return nil
    }

    public var folder: Folder? {
        if case .folder(let f) = self { return f }
        return nil
    }

    public var action: Action? {
        if case .action(let a) = self { return a }
        return nil
    }

    /// Name used for sorting and display.
    public var title: String {
        switch self {
        case .app(let a): a.title
        case .folder(let f): f.name
        case .action(let a): a.name
        }
    }

    /// Every app this item represents (one for an app, all contents for a folder, none for
    /// an action).
    public var apps: [AppRef] {
        switch self {
        case .app(let a): [a]
        case .folder(let f): f.apps
        case .action: []
        }
    }

    /// What this item adds to a folder: itself, or a folder's members (folders don't nest).
    public var members: [FolderMember] {
        switch self {
        case .app(let a): [.app(a)]
        case .folder(let f): f.items
        case .action(let a): [.action(a)]
        }
    }
}

extension GridItem: Codable {
    private enum CodingKeys: String, CodingKey { case type, app, folder, action }
    private enum Kind: String, Codable { case app, folder, action }

    /// An unknown `type` fails the item, which is skipped like any other unreadable entry, so a
    /// new item kind needs a `Grid.currentVersion` bump: older builds then say the file is from
    /// a newer version instead of dropping what they can't read.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .app: self = .app(try c.decode(AppRef.self, forKey: .app))
        case .folder: self = .folder(try c.decode(Folder.self, forKey: .folder))
        case .action: self = .action(try c.decode(Action.self, forKey: .action))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .app(let a):
            try c.encode(Kind.app, forKey: .type)
            try c.encode(a, forKey: .app)
        case .folder(let f):
            try c.encode(Kind.folder, forKey: .type)
            try c.encode(f, forKey: .folder)
        case .action(let a):
            try c.encode(Kind.action, forKey: .type)
            try c.encode(a, forKey: .action)
        }
    }
}

public struct AppRef: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// nil for the odd app without one.
    public var bundleID: String?
    /// Last known location of the bundle.
    public var path: String
    /// Last known name of the app, refreshed by the reconciler.
    public var name: String
    /// User rename; nil means use `name`.
    public var displayName: String?

    public init(id: UUID = UUID(), bundleID: String?, path: String, name: String? = nil, displayName: String? = nil) {
        self.id = id
        self.bundleID = bundleID
        self.path = path
        self.name = name ?? AppRef.defaultName(forPath: path)
        self.displayName = displayName
    }

    public var title: String { displayName ?? name }

    /// Identity used for matching against installed apps: bundle ID first, path otherwise.
    public var key: String { bundleID ?? path }

    /// nil for a missing or blank bundle ID: apps with an empty `CFBundleIdentifier`
    /// would otherwise all share one key and be taken for copies of each other.
    public static func usableBundleID(_ id: String?) -> String? {
        guard let id, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return id
    }

    public static func defaultName(forPath path: String) -> String {
        let last = (path as NSString).lastPathComponent
        return last.lowercased().hasSuffix(".app") ? String(last.dropLast(4)) : last
    }
}

/// Where a pruned app used to be. Indices are those before pruning, a fallback for when
/// none of the remembered neighbours is left; restoring in the order the apps were pruned
/// puts neighbours back side by side.
public struct PrunedApp: Codable, Equatable, Sendable {
    public var app: AppRef
    public var prunedAt: Date
    public var pageID: UUID
    public var index: Int
    /// Set when the app was inside a folder, which is recreated if pruning emptied it.
    public var folderID: UUID?
    public var folderName: String?
    public var folderIndex: Int?
    /// The prune itself emptied the folder; otherwise a vanished folder was the user's doing.
    public var folderEmptied: Bool?
    /// The prune emptied its page, which went too; it comes back at `pageIndex` with `pageTitle`.
    public var pageEmptied: Bool?
    public var pageIndex: Int?
    public var pageTitle: String?
    /// IDs of the items just before it on its page (and in its folder), nearest last. It goes
    /// back after the nearest one still there, so neighbours that never return don't shift it.
    public var before: [UUID]?
    public var folderBefore: [UUID]?
    /// IDs of the pages before its emptied page, nearest last, so that page comes back after
    /// the nearest one still there, even when pages pruned with it return in another order.
    public var pageBefore: [UUID]?

    public init(app: AppRef, prunedAt: Date, pageID: UUID, index: Int,
                folderID: UUID? = nil, folderName: String? = nil, folderIndex: Int? = nil,
                folderEmptied: Bool? = nil, pageEmptied: Bool? = nil, pageIndex: Int? = nil, pageTitle: String? = nil,
                before: [UUID]? = nil, folderBefore: [UUID]? = nil, pageBefore: [UUID]? = nil) {
        self.app = app
        self.prunedAt = prunedAt
        self.pageID = pageID
        self.index = index
        self.folderID = folderID
        self.folderName = folderName
        self.folderIndex = folderIndex
        self.folderEmptied = folderEmptied
        self.pageEmptied = pageEmptied
        self.pageIndex = pageIndex
        self.pageTitle = pageTitle
        self.before = before
        self.folderBefore = folderBefore
        self.pageBefore = pageBefore
    }
}

public struct Folder: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    /// What the folder holds, in order: apps and actions. Positions in a folder
    /// (`ItemLocation.folderIndex`, `PrunedApp.folderIndex`) count every member.
    public var items: [FolderMember]

    public init(id: UUID = UUID(), name: String, items: [FolderMember]) {
        self.id = id
        self.name = name
        self.items = items
    }

    public init(id: UUID = UUID(), name: String, apps: [AppRef] = []) {
        self.init(id: id, name: name, items: apps.map(FolderMember.app))
    }

    /// Only the apps, in order: what the reconciler, importers and `Grid.allApps` deal in.
    public var apps: [AppRef] { items.compactMap(\.app) }

    /// Only the actions, in order.
    public var actions: [Action] { items.compactMap(\.action) }

    /// The member IDs, in order.
    public var itemIDs: [UUID] { items.map(\.id) }
}

/// Something inside a folder: an app or an action. Folders don't nest.
public enum FolderMember: Equatable, Identifiable, Sendable {
    case app(AppRef)
    case action(Action)

    public var id: UUID {
        switch self {
        case .app(let a): a.id
        case .action(let a): a.id
        }
    }

    public var app: AppRef? {
        if case .app(let a) = self { return a }
        return nil
    }

    public var action: Action? {
        if case .action(let a) = self { return a }
        return nil
    }

    public var title: String {
        switch self {
        case .app(let a): a.title
        case .action(let a): a.name
        }
    }

    /// The member as a grid item, as it is shown, searched and dragged.
    public var gridItem: GridItem {
        switch self {
        case .app(let a): .app(a)
        case .action(let a): .action(a)
        }
    }

    /// An app or an action as a folder member; nil for a folder, as folders don't nest.
    public init?(_ item: GridItem) {
        switch item {
        case .app(let a): self = .app(a)
        case .action(let a): self = .action(a)
        case .folder: return nil
        }
    }
}

/// Written as a grid item is: `{"type":"app","app":{…}}` or `{"type":"action","action":{…}}`.
extension FolderMember: Codable {
    private enum CodingKeys: String, CodingKey { case type, app, action }
    private enum Kind: String, Codable { case app, action }

    /// An unknown `type` (a folder, or a kind from a newer build) fails this member alone.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switch try c.decode(Kind.self, forKey: .type) {
        case .app: self = .app(try c.decode(AppRef.self, forKey: .app))
        case .action: self = .action(try c.decode(Action.self, forKey: .action))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .app(let a):
            try c.encode(Kind.app, forKey: .type)
            try c.encode(a, forKey: .app)
        case .action(let a):
            try c.encode(Kind.action, forKey: .type)
            try c.encode(a, forKey: .action)
        }
    }
}

/// An application found on disk by `AppCatalog`.
public struct InstalledApp: Equatable, Hashable, Sendable {
    public var bundleID: String?
    public var path: String
    public var name: String
    /// `LSApplicationCategoryType`, e.g. `public.app-category.developer-tools`.
    public var category: String?

    public init(bundleID: String?, path: String, name: String, category: String? = nil) {
        self.bundleID = bundleID
        self.path = path
        self.name = name
        self.category = category
    }

    public var key: String { bundleID ?? path }

    public func makeRef() -> AppRef {
        AppRef(bundleID: bundleID, path: path, name: name)
    }
}

// Lenient decoding: missing or malformed optional keys (an ID that isn't a UUID, a number for a
// title) fall back to defaults so hand-edited or older files still load, and an entry that can't
// be read (an app without a path) is skipped, not the whole file.
extension Grid {
    private enum CodingKeys: String, CodingKey { case version, hasCreatedLayout, rows, columns, pages, atticFolderID, removedBundleIDs, recentlyPruned, hiddenActions }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Without it, any JSON object (`{}`, another app's settings) would read as an empty
        // layout. Null isn't a page list either and must trigger backup recovery. An empty
        // list stays valid: a file may hold only exclusions.
        guard c.contains(.pages), try !c.decodeNil(forKey: .pages) else {
            throw DecodingError.keyNotFound(CodingKeys.pages, .init(codingPath: c.codingPath, debugDescription: "No pages"))
        }
        // Missing, it's the default size. There but unreadable ("8.5", null, an object), it's
        // damaged: the default would cut every page that no longer fits, and that rearranged
        // layout would then be saved over the file and its backup. Whole numbers written as
        // text ("8") read, as the version does.
        func size(_ key: CodingKeys, default value: Int) throws -> Int {
            guard c.contains(key) else { return value }
            if let n = try? c.decode(Int.self, forKey: key) { return n }
            if let text = try? c.decode(String.self, forKey: key),
               let n = Int(text.trimmingCharacters(in: .whitespaces)) { return n }
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath + [key],
                                                    debugDescription: "the grid's \(key.stringValue) isn't a whole number"))
        }
        let rows = try size(.rows, default: 5)
        let columns = try size(.columns, default: 7)
        // `init` raises a size below 1 to 1, which GridStore's range check could then never
        // see: a damaged size would load as a 1×1 grid and be saved over the layout.
        guard rows >= 1, columns >= 1 else {
            throw DecodingError.dataCorrupted(.init(codingPath: c.codingPath,
                                                    debugDescription: "grid size \(rows)×\(columns) is out of range"))
        }
        self.init(
            rows: rows,
            columns: columns,
            pages: try c.decodeLossily(Page.self, forKey: .pages) ?? [],
            removedBundleIDs: Set(try c.decodeLossily(String.self, forKey: .removedBundleIDs, countingLayoutEntries: false) ?? []),
            // Keep readable restoration records even when another one is damaged.
            recentlyPruned: try c.decodeLossily(PrunedApp.self, forKey: .recentlyPruned, restoration: true, allowNull: true) ?? [],
            hiddenActions: try c.decodeLossily(Action.self, forKey: .hiddenActions, restoration: true, allowNull: true) ?? []
        )
        // GridStore reads the version first, also when written as text, and rejects bad ones.
        version = (try? c.decodeIfPresent(Int.self, forKey: .version)) ?? 1
        hasCreatedLayout = (try? c.decodeIfPresent(Bool.self, forKey: .hasCreatedLayout)) ?? false
        atticFolderID = try? c.decode(UUID.self, forKey: .atticFolderID)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        if hasCreatedLayout { try c.encode(true, forKey: .hasCreatedLayout) }
        try c.encode(rows, forKey: .rows)
        try c.encode(columns, forKey: .columns)
        try c.encode(pages, forKey: .pages)
        try c.encodeIfPresent(atticFolderID, forKey: .atticFolderID)
        // Sorted, so saving the same grid twice writes the same bytes.
        try c.encode(removedBundleIDs.sorted(), forKey: .removedBundleIDs)
        try c.encode(recentlyPruned, forKey: .recentlyPruned)
        if !hiddenActions.isEmpty { try c.encode(hiddenActions, forKey: .hiddenActions) }
    }
}

extension Page {
    private enum CodingKeys: String, CodingKey { case id, title, items }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            title: try? c.decodeIfPresent(String.self, forKey: .title),
            items: try c.decodeLossily(GridItem.self, forKey: .items) ?? []
        )
    }
}

extension AppRef {
    private enum CodingKeys: String, CodingKey { case id, bundleID, path, name, displayName }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            bundleID: AppRef.usableBundleID(try? c.decodeIfPresent(String.self, forKey: .bundleID)),
            path: try c.decode(String.self, forKey: .path),
            name: try? c.decodeIfPresent(String.self, forKey: .name),
            displayName: try? c.decodeIfPresent(String.self, forKey: .displayName)
        )
    }
}

extension Folder {
    private enum CodingKeys: String, CodingKey { case id, name, apps, items }

    /// `items` when present; otherwise the older `apps` list, every entry an app.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let items: [FolderMember] = if c.contains(.items) {
            try c.decodeLossily(FolderMember.self, forKey: .items) ?? []
        } else {
            (try c.decodeLossily(AppRef.self, forKey: .apps) ?? []).map(FolderMember.app)
        }
        self.init(
            id: (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID(),
            name: (try? c.decodeIfPresent(String.self, forKey: .name)) ?? String(localized: "Folder"),
            items: items
        )
    }

    /// Writes `items`, and `apps` too while every member is an app, so a build that only
    /// knows `apps` still opens app-only folders.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        if items.allSatisfy({ $0.app != nil }) { try c.encode(apps, forKey: .apps) }
        try c.encode(items, forKey: .items)
    }
}

