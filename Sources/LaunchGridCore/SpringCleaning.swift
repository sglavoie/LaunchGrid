import Foundation

/// When each item on the grid was last in use, for spring cleaning: opened from LaunchGrid, or
/// (for an app) seen running, however it was opened. Kept by `Usage.key(for:)`, with a time and
/// whether it was a use at all: an item never used since LaunchGrid began counting holds the time
/// counting began for it instead. Only what LaunchGrid saw happen; nothing is read from the disk.
public struct LastUse: Equatable, Sendable {
    public struct Mark: Equatable, Sendable {
        /// Seconds since the reference date.
        public var at: Double
        /// False while `at` is only when counting began.
        public var used: Bool
        /// When it left the grid, while it's away: back soon (an undo, an app updating), it
        /// carries on; back after `returnAfter`, counting starts again.
        public var away: Double?

        public init(at: Double, used: Bool, away: Double? = nil) {
            self.at = at
            self.used = used
            self.away = away
        }

        public var date: Date { Date(timeIntervalSinceReferenceDate: at) }
    }

    /// A use this soon after the last one isn't written down again: an app left running
    /// is seen at every refresh, and the record only needs to be right to the hour.
    public static let step: TimeInterval = 3600

    /// Away from the grid longer than this, an item counts as new when it comes back.
    public static let returnAfter: TimeInterval = 24 * 3600
    /// Away from the grid longer than this, an item is forgotten.
    public static let forgetAfter: TimeInterval = 30 * 24 * 3600

    public private(set) var marks: [String: Mark]
    private var hasTrackedLayout: Bool

    public init(marks: [String: Mark] = [:]) {
        self.marks = marks
        hasTrackedLayout = !marks.isEmpty
    }

    public func mark(for key: String) -> Mark? { marks[key] }

    /// Starts counting for new keys from `date`. The first tracked layout can use earlier
    /// opens from `usage`. Keys no longer in `keys` are marked away, and forgotten
    /// after `forgetAfter`; one back within `returnAfter` carries on where it was, as after an
    /// undo, and one back later starts again. Returns whether anything changed.
    @discardableResult
    public mutating func track(_ keys: Set<String>, usage: Usage = Usage(), at date: Date = Date()) -> Bool {
        let before = marks
        let now = date.timeIntervalSinceReferenceDate
        let firstLayout = !hasTrackedLayout
        hasTrackedLayout = true
        for (key, mark) in marks {
            if keys.contains(key) {
                guard let away = mark.away else { continue }
                if now - away > Self.returnAfter || now < away {
                    marks[key] = nil        // back after a long while: counted below as new
                } else {
                    marks[key]?.away = nil
                }
            } else if let away = mark.away {
                if now - away > Self.forgetAfter || now < away { marks[key] = nil }
            } else {
                marks[key]?.away = now
            }
        }
        for key in keys where marks[key] == nil {
            if firstLayout, let opened = usage.entries[key], opened.at <= now {
                marks[key] = Mark(at: opened.at, used: true)
            } else {
                marks[key] = Mark(at: now, used: false)
            }
        }
        return firstLayout || marks != before
    }

    /// Notes the keys as used at `date`. A key already used within `step` is left as it is.
    /// Returns whether anything changed.
    @discardableResult
    public mutating func noteUsed(_ keys: some Sequence<String>, at date: Date = Date()) -> Bool {
        let now = date.timeIntervalSinceReferenceDate
        var changed = false
        for key in keys {
            if let mark = marks[key], mark.used, mark.away == nil, now - mark.at < Self.step, now >= mark.at { continue }
            marks[key] = Mark(at: now, used: true, away: marks[key]?.away)
            changed = true
        }
        return changed
    }

    // MARK: Storage, as a property list

    /// Each key's time, then 1 for a use or 0 for when counting began, then when it left the
    /// grid, if it did.
    public var propertyList: [String: [Double]] {
        marks.mapValues { [$0.at, $0.used ? 1 : 0] + ($0.away.map { [$0] } ?? []) }
    }

    public init(propertyList: Any?) {
        var marks: [String: Mark] = [:]
        for (key, value) in (propertyList as? [String: Any]) ?? [:] {
            guard let list = value as? [Double], (2...3).contains(list.count), list.allSatisfy(\.isFinite) else { continue }
            marks[key] = Mark(at: list[0], used: list[1] != 0, away: list.count == 3 ? list[2] : nil)
        }
        self.marks = marks
        // An empty saved dictionary also means tracking started: all its items can age out.
        hasTrackedLayout = propertyList is [String: Any]
    }
}

/// Spring cleaning: what on the grid hasn't been used for a while, so it can be put away in the
/// attic (a folder at the end of the grid) or removed, and how far a tile has faded meanwhile.
public enum SpringCleaning {
    /// How long something goes unused before it's offered for putting away.
    public enum Period: String, CaseIterable, Identifiable, Sendable {
        case oneMonth, threeMonths, sixMonths, oneYear
        public var id: String { rawValue }

        public var interval: TimeInterval {
            let day: TimeInterval = 24 * 3600
            switch self {
            case .oneMonth: return 30 * day
            case .threeMonths: return 91 * day
            case .sixMonths: return 182 * day
            case .oneYear: return 365 * day
            }
        }
    }

    /// Something on the grid that hasn't been used for the period.
    public struct Candidate: Equatable, Identifiable, Sendable {
        public var item: GridItem
        public var key: String
        /// When it was last used, or when counting began if it never was (`everUsed`).
        public var since: Date
        public var everUsed: Bool
        /// The page it's on, and the folder holding it, if any.
        public var page: Int
        public var folderName: String?

        public var id: UUID { item.id }
    }

    /// The apps and actions on the grid's pages not used for `period` by `now`, the longest
    /// unused first: not the ones kept (`kept`, by key), nor those already in the attic.
    /// Folders aren't candidates themselves; what's in them is. Items with no mark yet aren't
    /// either: counting hasn't begun for them.
    public static func candidates(in grid: Grid, lastUse: LastUse, kept: Set<String> = [], attic: UUID? = nil,
                                  period: TimeInterval, now: Date = Date()) -> [Candidate] {
        var found: [Candidate] = []
        func consider(_ item: GridItem, page: Int, folder: Folder?) {
            guard let key = Usage.key(for: item), !kept.contains(key), let mark = lastUse.mark(for: key),
                  mark.away == nil, now.timeIntervalSince(mark.date) >= period else { return }
            found.append(Candidate(item: item, key: key, since: mark.date, everUsed: mark.used,
                                   page: page, folderName: folder?.name))
        }
        for (p, page) in grid.pages.enumerated() {
            for item in page.items {
                if case .folder(let folder) = item {
                    guard folder.id != (attic ?? grid.atticFolderID) else { continue }
                    for member in folder.items { consider(member.gridItem, page: p, folder: folder) }
                } else {
                    consider(item, page: p, folder: nil)
                }
            }
        }
        // Stable: the same age keeps grid order.
        return found.enumerated().sorted { a, b in
            a.element.since != b.element.since ? a.element.since < b.element.since : a.offset < b.offset
        }.map(\.element)
    }

    /// How far a tile unused since `since` has faded, 0 to 1: nothing for the first half of
    /// `period`, then a little more each day, all the way when it's offered for putting away.
    public static func fade(since: Date, period: TimeInterval, now: Date = Date()) -> Double {
        guard period > 0 else { return 0 }
        let age = now.timeIntervalSince(since)
        return min(1, max(0, (age - period / 2) / (period / 2)))
    }
}
