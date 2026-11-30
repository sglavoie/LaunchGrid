import AppKit
import Observation
import SwiftUI
import LaunchGridCore

/// Fixed rows × columns geometry. Hit-testing is plain arithmetic.
struct GridLayout {
    var size: CGSize
    var rows: Int
    var columns: Int
    /// The widest a cell may be, as a multiple of its height. Past it, the grid keeps that
    /// shape and stands centred, with the margins beside it, so a grid with fewer columns than
    /// its display suits keeps its icons together rather than spreading them to the edges.
    /// Nil (folders): cells fill the width.
    var maxCellAspect: CGFloat? = nil

    /// The page's grid: no wider a cell than this many times its height.
    static let pageCellAspect: CGFloat = 1.3

    var cell: CGSize {
        let height = size.height / CGFloat(max(rows, 1))
        var width = size.width / CGFloat(max(columns, 1))
        if let maxCellAspect, height > 0 { width = min(width, height * maxCellAspect) }
        return CGSize(width: width, height: height)
    }

    /// From the left edge to the first column: the margin each side of a grid held to
    /// `maxCellAspect`, else nothing.
    var inset: CGFloat { max(0, (size.width - cell.width * CGFloat(max(columns, 1))) / 2) }

    func center(_ index: Int) -> CGPoint {
        let c = index % columns, r = index / columns
        return CGPoint(x: inset + (CGFloat(c) + 0.5) * cell.width, y: (CGFloat(r) + 0.5) * cell.height)
    }

    /// Cell under a point in local coordinates, clamped to the grid.
    func cellIndex(at p: CGPoint) -> Int? {
        // View measurements can disappear during a drag. Dividing by a zero-sized cell
        // produces NaN or infinity, which traps when converted to an integer.
        guard rows > 0, columns > 0, cell.width > 0, cell.height > 0,
              cell.width.isFinite, cell.height.isFinite, p.x.isFinite, p.y.isFinite,
              p.y >= -cell.height * 0.5, p.y <= size.height + cell.height * 0.5 else { return nil }
        let c = Int(min(max((p.x - inset) / cell.width, 0), CGFloat(columns - 1)))
        let r = Int(min(max(p.y / cell.height, 0), CGFloat(rows - 1)))
        return r * columns + c
    }

    /// The size of the name under an icon of `iconSize`: larger with larger icons, so a big
    /// grid on a large display doesn't leave tiny names under big icons.
    static func labelFontSize(iconSize: CGFloat) -> CGFloat { max(11, min(15, iconSize * 0.11)) }

    /// Below an icon, for its name: the spacing and one line of text (`ItemView`).
    static func labelHeight(iconSize: CGFloat) -> CGFloat { (labelFontSize(iconSize: iconSize) * 1.25).rounded(.up) + 6 }

    /// With `labels`, small enough to leave its name room in the cell, so a short cell (a
    /// small window, many rows, large icons) doesn't put names over the icons below. At least
    /// 24 points, unless even that would overflow the cell.
    func iconSize(scale: Double, labels: Bool = false) -> CGFloat {
        let fit = min(cell.width * 0.7, cell.height * 0.7)
        let most = min(cell.width, cell.height) * 0.9
        var size = min(fit * scale, most, 176)
        // A smaller icon has a smaller name, so the room this leaves is enough.
        if labels { size = min(size, cell.height - Self.labelHeight(iconSize: size)) }
        return max(min(24, most), size)
    }

    /// The rows × columns that suit a page area of `size`: five rows, as Launchpad has, on
    /// ordinary displays (more on tall ones, fewer in a small window), and as many columns as
    /// keep each cell about 1.3 times as wide as it is tall. So a wide display gets more
    /// columns rather than wide gaps between the icons, and its icons stay large.
    static func suggestedSize(forPageArea size: CGSize) -> (rows: Int, columns: Int) {
        guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else { return (5, 7) }
        let rows = switch size.height {
        case ..<420: 3
        case ..<560: 4
        case ..<1150: 5
        case ..<1500: 6
        default: 7
        }
        let cellHeight = size.height / CGFloat(rows)
        let columns = Int((size.width / (cellHeight * 1.3)).rounded())
        return (rows, min(max(columns, 4), 12))
    }

    /// Whether a name fits under an icon of `iconSize`; when not, names are left out.
    func labelsFit(iconSize: CGFloat) -> Bool {
        iconSize + Self.labelHeight(iconSize: iconSize) <= cell.height
    }

    /// Where the icon of cell `index` is drawn: the icon and its name are centred together,
    /// so with a name under it the icon sits above the cell's centre.
    func iconCenter(_ index: Int, iconSize: CGFloat, labels: Bool) -> CGPoint {
        var c = center(index)
        if labels && labelsFit(iconSize: iconSize) { c.y -= Self.labelHeight(iconSize: iconSize) / 2 }
        return c
    }
}

enum FolderLayout {
    /// The grid's columns: how a full folder page is laid out and counted (`perPage`).
    static func columns(_ grid: Grid) -> Int { grid.columns }
    /// The columns an open folder shows: the grid's, or as many as its apps when they don't
    /// fill one row, so a small folder opens as a card as wide as what's in it rather than a
    /// band across the screen with the grid showing through its empty half.
    static func columns(apps: Int, grid: Grid) -> Int { max(1, min(columns(grid), apps)) }
    static func maxRows(_ grid: Grid) -> Int { max(1, grid.rows - 1) }
    static func perPage(_ grid: Grid) -> Int { columns(grid) * maxRows(grid) }

    static func pageCount(apps: Int, grid: Grid) -> Int {
        max(1, Int(ceil(Double(apps) / Double(perPage(grid)))))
    }

    static func rows(apps: Int, grid: Grid) -> Int {
        max(1, min(maxRows(grid), Int(ceil(Double(apps) / Double(columns(grid))))))
    }
}

extension CGPoint {
    /// This point moved down by `y` (up when negative).
    func offset(y: CGFloat) -> CGPoint { CGPoint(x: x, y: self.y + y) }
}

/// Where search results go. On the first page the top hit stands alone on the first row,
/// larger and centred, with a line about it under its name; the rest follow in rows of the
/// grid's columns, each row centred, so a few results gather under the search field rather
/// than along its left edge. With only a few results (`sharedTopRow`), they all stand on the
/// first row, as large as the top hit. Later pages hold plain centred rows. Drawing,
/// hit-testing (file drops) and the arrow keys all read this.
struct SearchLayout {
    /// The page grid the results share their cells with.
    var grid: GridLayout
    /// The results on this page.
    var count: Int
    /// Whether the first result is the top hit, on a row of its own: on the first page.
    var hero: Bool
    /// The least a row below the top hit may be: an ordinary icon, its name and a margin.
    var minRowHeight: CGFloat = 0
    /// The line under the top hit's name (`captionHeight`), for its row to make room for;
    /// 0 without names.
    var captionRoom: CGFloat = 0

    /// What the rows below the top hit may give up for it in a tight grid: most of their
    /// margin, leaving their icons and names clear of each other.
    static let rowSlack: CGFloat = 12

    var cell: CGSize { grid.cell }

    /// The top hit's row is taller than the rest, for its larger icon and the line under its
    /// name, out of the room the rows below have to spare.
    var heroRowHeight: CGFloat { rowHeights.hero }

    /// The rows below the top hit's.
    var rowHeight: CGFloat { rowHeights.rest }

    /// Whether the top hit's row has room for the line under its name. When even the rows
    /// below giving up their margin isn't enough, it goes without, rather than running over
    /// the row below.
    var heroFitsCaption: Bool { !hero || heroRowHeight + 0.5 >= minRowHeight + captionRoom }

    /// The rows below the top hit's that hold results on this page.
    private var rowsInUseBelow: Int {
        let below = max(0, count - topRowCount)
        return min(max(grid.rows, 1) - 1, (below + columns - 1) / columns)
    }

    /// The top hit's row and the rows below it. The top hit's row is meant to be 1.3 cells
    /// tall, and at least tall enough for its name and caption. In a tight grid (large icons,
    /// many rows) the rows below each want more than a cell, which would leave it no more than
    /// one, crowding the row under it: it takes its height from the rows that hold no results
    /// instead, as the page's bottom stays empty. Only rows in use count, so it keeps its
    /// height as results come and go, until the page is full. Then the rows in use give up
    /// some of their margin for its caption, and failing that, the caption goes.
    private var rowHeights: (hero: CGFloat, rest: CGFloat) {
        let rows = max(grid.rows, 1), h = grid.size.height
        guard hero else { return (cell.height, cell.height) }
        guard rows > 1 else { return (h, cell.height) }
        let others = max(minRowHeight, (h - cell.height * 1.3) / CGFloat(rows - 1))
        var heroHeight = max(cell.height, h - others * CGFloat(rows - 1))
        var rest = (h - heroHeight) / CGFloat(rows - 1)
        let needed = minRowHeight + captionRoom
        let target = max(cell.height * 1.3, needed)
        let used = CGFloat(rowsInUseBelow)
        if heroHeight < target {
            heroHeight = max(heroHeight, min(target, h - used * rest))
        }
        if heroHeight < needed, used > 0 {
            let least = min(rest, minRowHeight - Self.rowSlack)
            rest = max(least, min(rest, (h - needed) / used))
            heroHeight = max(heroHeight, min(needed, h - used * rest))
        }
        return (heroHeight, rest)
    }

    /// At most this many results all stand on the top hit's row, as large as it.
    static let sharedTopRow = 3

    /// How many results are on the top hit's row: all of them when there are few, else the
    /// top hit alone. None on later pages.
    var topRowCount: Int { hero ? (count <= Self.sharedTopRow ? max(count, 1) : 1) : 0 }

    /// Whether result `i` is on the top hit's row, drawn as large as it.
    func inTopRow(_ i: Int) -> Bool { hero && i < topRowCount }

    /// From one result's centre to the next along `row`: the top hit's row, holding larger
    /// icons, spaces them wider, as far as the width allows.
    func spacing(ofRow row: Int) -> CGFloat {
        guard hero, row == 0, topRowCount > 1 else { return cell.width }
        return max(cell.width, min(cell.width * 1.6, grid.size.width / CGFloat(topRowCount)))
    }

    private func rowTop(_ row: Int) -> CGFloat {
        guard hero else { return CGFloat(row) * cell.height }
        return row == 0 ? 0 : heroRowHeight + CGFloat(row - 1) * rowHeight
    }

    private func height(ofRow row: Int) -> CGFloat { hero && row == 0 ? heroRowHeight : rowHeight }

    private func row(at y: CGFloat) -> Int {
        guard hero else { return Int(y / cell.height) }
        return y < heroRowHeight ? 0 : 1 + Int((y - heroRowHeight) / max(rowHeight, 1))
    }
    private var columns: Int { max(grid.columns, 1) }

    // MARK: Pages

    /// How many results the first page holds: the top hit, then full rows below it.
    static func firstPageCapacity(_ g: Grid) -> Int { 1 + max(g.columns, 1) * max(0, g.rows - 1) }

    static func capacity(page: Int, grid g: Grid) -> Int { page == 0 ? firstPageCapacity(g) : max(g.capacity, 1) }

    /// The index, among all results, of a page's first.
    static func pageStart(_ page: Int, grid g: Grid) -> Int {
        page <= 0 ? 0 : firstPageCapacity(g) + (page - 1) * max(g.capacity, 1)
    }

    static func pageCount(results n: Int, grid g: Grid) -> Int {
        let first = firstPageCapacity(g), rest = max(g.capacity, 1)
        return n <= first ? 1 : 1 + (n - first + rest - 1) / rest
    }

    /// The page a result is on, from its index among all results.
    static func page(of index: Int, grid g: Grid) -> Int {
        let first = firstPageCapacity(g)
        return index < first ? 0 : 1 + (index - first) / max(g.capacity, 1)
    }

    // MARK: Places

    /// Result `i`'s row, and its place along that row.
    func slot(_ i: Int) -> (row: Int, column: Int) {
        guard hero else { return (i / columns, i % columns) }
        let top = topRowCount
        if i < top { return (0, i) }
        return (1 + (i - top) / columns, (i - top) % columns)
    }

    /// The index of the result at `column` along `row`, if there is one.
    func index(row: Int, column: Int) -> Int? {
        guard row >= 0, column >= 0, column < itemsInRow(row) else { return nil }
        let i = hero ? (row == 0 ? column : topRowCount + (row - 1) * columns + column) : row * columns + column
        return i < count ? i : nil
    }

    func itemsInRow(_ row: Int) -> Int {
        guard row >= 0, count > 0 else { return 0 }
        if hero {
            if row == 0 { return min(count, topRowCount) }
            return max(0, min(columns, count - topRowCount - (row - 1) * columns))
        }
        return max(0, min(columns, count - row * columns))
    }

    func center(_ i: Int) -> CGPoint {
        let (row, column) = slot(i)
        let n = CGFloat(max(itemsInRow(row), 1))
        let step = spacing(ofRow: row)
        let left = (grid.size.width - n * step) / 2
        return CGPoint(x: left + (CGFloat(column) + 0.5) * step, y: rowTop(row) + height(ofRow: row) / 2)
    }

    /// The result under a point in local coordinates; nil between and beside them.
    func index(at p: CGPoint) -> Int? {
        guard count > 0, cell.width > 0, cell.height > 0, cell.width.isFinite, cell.height.isFinite,
              p.x.isFinite, p.y.isFinite, p.y >= 0 else { return nil }
        let row = row(at: p.y)
        let n = itemsInRow(row)
        guard n > 0 else { return nil }
        let step = spacing(ofRow: row)
        let left = (grid.size.width - CGFloat(n) * step) / 2
        let x = (p.x - left) / step
        guard x >= 0 else { return nil }
        return index(row: row, column: Int(x))
    }

    /// ↑ or ↓ from result `i`: the result in the row above or below that is nearest across,
    /// as rows of different lengths stand centred. Nil past the top or bottom row.
    func vertical(from i: Int, by delta: Int) -> Int? {
        let row = slot(i).row + delta
        let n = itemsInRow(row)
        guard n > 0 else { return nil }
        let x = center(i).x
        return (0..<n).compactMap { index(row: row, column: $0) }
            .min { abs(center($0).x - x) < abs(center($1).x - x) }
    }

    // MARK: The top hit

    /// How far up the others on the top hit's row stand, so their icons line up with its icon
    /// when it has a line under its name (`captionHeight`) and they don't.
    func topRowLift(heroIconSize: CGFloat, heroCaption: Bool) -> CGFloat {
        topRowCount > 1 && heroCaption && heroFitsCaption ? Self.captionHeight(iconSize: heroIconSize) / 2 : 0
    }

    /// How wide a tile on the top hit's row is drawn: room for its icon and the line under
    /// it, never past the next one's.
    func topRowWidth(heroIconSize: CGFloat) -> CGFloat {
        let wide = max(cell.width, heroIconSize * 1.9)
        return topRowCount > 1 ? min(wide, spacing(ofRow: 0)) : wide
    }

    /// The top hit's icon: larger than the rest, as far as its cell leaves room for its name
    /// and the line under it; in a tight grid, the same size as theirs.
    func heroIconSize(iconSize: CGFloat, labels: Bool) -> CGFloat {
        let wanted = iconSize * 1.3
        let room = labels
            ? heroRowHeight - 16 - GridLayout.labelHeight(iconSize: wanted) - Self.captionHeight(iconSize: wanted)
            : heroRowHeight * 0.85
        return max(iconSize, min(wanted, room, cell.width * 0.9))
    }

    static func minRowHeight(iconSize: CGFloat, labels: Bool) -> CGFloat {
        iconSize + 16 + (labels ? GridLayout.labelHeight(iconSize: iconSize) : 0)
    }

    /// The line under the top hit's name.
    static func captionHeight(iconSize: CGFloat) -> CGFloat { (max(10, min(13, iconSize * 0.12)) * 1.3).rounded(.up) + 2 }
}

/// Live state of an item drag (or a background swipe drag).
@MainActor @Observable
final class DragController {
    enum Source: Equatable { case page, folder(UUID) }

    var active = false
    var ids: [UUID] = []
    var primary: GridItem?
    var source: Source = .page
    /// Pointer location in the root coordinate space.
    var location: CGPoint = .zero {
        didSet { if active { sampleTilt() } }
    }
    /// How far the dragged icon leans, in degrees: into the way it's moving, as something held
    /// by its top would, and upright again once it stops (`settleTilt`).
    var tilt: Double = 0
    @ObservationIgnored private var lastSample: (point: CGPoint, time: CFTimeInterval)?
    /// From the pointer to the picked-up icon's centre, so the icon stays where it was grabbed.
    var grabOffset: CGSize = .zero
    /// Insertion index among the non-dragged items of the current page (or open folder).
    var gap: Int?
    /// Item the pointer has dwelt on long enough to merge with.
    var mergeTarget: UUID?

    /// A gap move waiting for the pointer to settle, so passing over icons doesn't shuffle them.
    @ObservationIgnored var pendingGap: Int?
    @ObservationIgnored var pendingGapSince = Date()
    @ObservationIgnored var candidate: UUID?
    @ObservationIgnored var candidateSince = Date()
    @ObservationIgnored var edgeSide = 0
    @ObservationIgnored var edgeSince = Date()
    @ObservationIgnored var decided = false
    @ObservationIgnored var gestureStart: CGPoint = .zero
    @ObservationIgnored var panning = false
    /// The page a pan started on: one turned meanwhile (Tab, the wheel) ends the pan.
    @ObservationIgnored var panPage = 0
    /// The open folder's page when the drag started, shown again if it's cancelled.
    @ObservationIgnored var sourceFolderPage = 0
    /// Keyboard focus in the open folder when the drag started: dragging out closes the
    /// folder, which drops it, and a cancel that reopens the folder puts it back.
    @ObservationIgnored var sourceFolderFocus: Int?
    @ObservationIgnored var timer: Timer?
    /// Start of a gesture cancelled while still in progress (Esc, hiding). Its remaining
    /// events are ignored instead of starting a new drag.
    @ObservationIgnored var abandonedStart: CGPoint?

    // Frames reported by views, in root coordinates.
    @ObservationIgnored var pagerFrame: CGRect = .zero
    /// `pagerFrame`'s size, observed, for views sized from it (an open folder): the frame
    /// itself also moves with every swipe, which mustn't redraw them.
    var pagerSize: CGSize = .zero
    @ObservationIgnored var folderPanelFrame: CGRect = .zero
    @ObservationIgnored var folderGridFrame: CGRect = .zero
    @ObservationIgnored var menuButtonFrame: CGRect = .zero
    /// Where root coordinates start in the hosting view: below the title bar in Window mode.
    @ObservationIgnored var rootOrigin: CGPoint = .zero
    /// The overlay's size, for where the background draws back toward (`BackgroundEntrance`).
    @ObservationIgnored var rootSize: CGSize = .zero

    func isDragged(_ id: UUID) -> Bool { active && ids.contains(id) }

    /// The most the icon leans, at a brisk sideways move.
    static let maxTilt: Double = 9

    /// Leans the icon by how fast the pointer moves sideways, smoothed over a few events.
    private func sampleTilt() {
        let now = CACurrentMediaTime()
        defer { lastSample = (location, now) }
        guard let last = lastSample, now - last.time > 0.002, now - last.time < 0.25 else { return }
        let speed = Double(location.x - last.point.x) / (now - last.time)
        let target = max(-Self.maxTilt, min(Self.maxTilt, speed / 140))
        let next = tilt * 0.65 + target * 0.35
        if abs(next - tilt) > 0.05 { tilt = next }
    }

    /// Back upright once the pointer has rested a moment (from the drag's timer).
    func settleTilt() {
        guard tilt != 0, let last = lastSample, CACurrentMediaTime() - last.time > 0.08 else { return }
        tilt = 0
    }

    /// Centre of the dragged icon. Drop targets are found under it rather than under the
    /// pointer, so what lands is what the icon covers.
    var iconCenter: CGPoint { CGPoint(x: location.x + grabOffset.width, y: location.y + grabOffset.height) }

    /// Cancels the drag; the rest of the gesture in progress, if any, is ignored.
    func cancel() {
        if decided { abandonedStart = gestureStart }
        reset()
    }

    /// Clears all drag state once a gesture has ended.
    func reset() {
        timer?.invalidate()
        timer = nil
        active = false
        ids = []
        primary = nil
        grabOffset = .zero
        gap = nil
        pendingGap = nil
        mergeTarget = nil
        candidate = nil
        decided = false
        panning = false
        edgeSide = 0
        tilt = 0
        lastSample = nil
    }
}

private let debugDrag = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DRAG"] != nil

extension AppState {
    static let mergeDwell: TimeInterval = 0.4
    static let edgeDwell: TimeInterval = 0.6
    static let reorderDwell: TimeInterval = 0.18

    /// Drag motion (lifts, gap shifts, merge highlights) and the long-press into edit mode; none
    /// with Reduce Motion, so icons change place without sliding.
    static func dragMotion(_ animation: Animation) -> Animation? {
        Motion.reduced ? nil : animation
    }

    var pageLayout: GridLayout {
        GridLayout(size: drag.pagerFrame.size, rows: grid.rows, columns: grid.columns, maxCellAspect: GridLayout.pageCellAspect)
    }

    /// The grid size that suits the display the grid is on (`GridLayout.suggestedSize`): from
    /// the pages' measured area, or before the grid has shown, the screen less the bar above
    /// the pages, the dots below them and the margins beside them.
    var suggestedGridSize: (rows: Int, columns: Int) {
        var area = drag.pagerSize
        if area.width <= 0 || area.height <= 0, let screen = BackgroundPicture.screen(screenID) {
            let frame = prefs.windowMode == .fullScreen ? screen.frame : screen.visibleFrame
            // As measured on a full-screen grid: the bar, title line, dots and their padding
            // take about 290 points of the height (with the menu bar), the margins 96 of the width.
            area = CGSize(width: frame.width - 96, height: frame.height - 290)
        }
        return GridLayout.suggestedSize(forPageArea: area)
    }

    var pageIconSize: CGFloat { pageLayout.iconSize(scale: prefs.iconScale, labels: prefs.showLabels) }

    /// Where the search results on the page shown are (`SearchLayout`).
    var searchLayout: SearchLayout {
        let labels = prefs.showLabels && pageLayout.labelsFit(iconSize: pageIconSize)
        return SearchLayout(grid: pageLayout, count: searchResults.count, hero: searchPage == 0,
                            minRowHeight: SearchLayout.minRowHeight(iconSize: pageIconSize, labels: labels),
                            captionRoom: labels ? SearchLayout.captionHeight(iconSize: pageIconSize) : 0)
    }

    var folderIconSize: CGFloat { folderIconSize(folderLayout) }

    /// As on the page, at least 24 points (the page's can be smaller in a dense grid in a small
    /// window, where the folder has more room), unless the folder's own cells are smaller still.
    func folderIconSize(_ layout: GridLayout) -> CGFloat {
        min(max(pageIconSize, 24), layout.iconSize(scale: prefs.iconScale, labels: prefs.showLabels))
    }

    /// Centre of the icon in cell `index` of the page, or of the open folder's page shown.
    func iconCenter(_ index: Int, inFolder: Bool) -> CGPoint {
        inFolder ? folderLayout.iconCenter(index, iconSize: folderIconSize, labels: prefs.showLabels)
            : pageLayout.iconCenter(index, iconSize: pageIconSize, labels: prefs.showLabels)
    }

    var folderLayout: GridLayout {
        GridLayout(size: drag.folderGridFrame.size,
                   rows: FolderLayout.rows(apps: openFolder?.items.count ?? 0, grid: grid),
                   columns: FolderLayout.columns(apps: openFolder?.items.count ?? 0, grid: grid))
    }

    /// Items of a page as displayed during a drag: dragged ones removed.
    func remainingItems(page: Int) -> [GridItem] {
        guard grid.pages.indices.contains(page) else { return [] }
        let items = grid.pages[page].items
        return drag.active ? items.filter { !drag.ids.contains($0.id) } : items
    }

    /// Members of the open folder as displayed during a drag: dragged ones removed.
    func remainingFolderItems() -> [FolderMember] {
        guard let f = openFolder else { return [] }
        return drag.active ? f.items.filter { !drag.ids.contains($0.id) } : f.items
    }

    /// The open folder's pages as shown: during a drag from it, the members left plus the gap
    /// the dragged ones go into, so several dragged at once don't count as more pages.
    var shownFolderPageCount: Int {
        guard let f = openFolder else { return 0 }
        guard drag.active, case .folder(f.id) = drag.source else { return FolderLayout.pageCount(apps: f.items.count, grid: grid) }
        return FolderLayout.pageCount(apps: remainingFolderItems().count + 1, grid: grid)
    }

    /// Whether the pager shows an extra empty page to drop onto.
    var showsVirtualPage: Bool { drag.active && currentPage >= grid.pages.count }

    // MARK: Gesture entry points

    func dragChanged(start: CGPoint, location: CGPoint) {
        if debugDrag { NSLog("drag changed start=\(start) loc=\(location) active=\(drag.active) gap=\(String(describing: drag.gap)) cand=\(String(describing: drag.candidate)) merge=\(String(describing: drag.mergeTarget)) pager=\(drag.pagerFrame)") }
        if let abandoned = drag.abandonedStart {
            if abandoned == start { return }
            drag.abandonedStart = nil // A new gesture: its end event never arrived.
        }
        if drag.decided && start != drag.gestureStart {
            // A new gesture while the last one is still decided: its end never arrived.
            // Finish cancellation before hit-testing again: leave any temporary page,
            // reopen the source folder and apply scans deferred by the abandoned drag.
            cancelDrag()
            drag.abandonedStart = nil // This event already belongs to the new gesture.
            swipeOffset = 0
        }
        if !drag.decided {
            drag.decided = true
            drag.gestureStart = start
            if !beginItemDrag(at: start) {
                drag.panning = canPan && drag.pagerFrame.contains(start)
                drag.panPage = currentPage
            }
        }
        if drag.panning {
            // A search, an open folder or a rename started mid-pan (from the keyboard) ends the
            // pan, as it ends a trackpad swipe: the pages behind them stay where they were.
            // So does a page turned meanwhile, which the release would otherwise turn again.
            guard panContinues else { abandonPan(); return }
            swipeOffset = swipeOffset(for: location.x - start.x, width: drag.pagerFrame.width)
            return
        }
        guard drag.active else { return }
        drag.location = location
        updateTargets()
    }

    func dragEnded(start: CGPoint, location: CGPoint, predicted: CGPoint) {
        if debugDrag { NSLog("drag ended loc=\(location) active=\(drag.active) gap=\(String(describing: drag.gap)) merge=\(String(describing: drag.mergeTarget))") }
        if drag.abandonedStart == start {
            drag.abandonedStart = nil
            return
        }
        // A previous gesture can end after a new one has started. Its release must not
        // drop (or reset) the new drag at the old gesture's pointer position.
        guard drag.decided, drag.gestureStart == start else { return }
        defer {
            drag.reset()
            dragFinished()
        }
        if drag.panning {
            guard panContinues else { abandonPan(); return }
            let w = max(drag.pagerFrame.width, 1)
            let dx = location.x - start.x, flick = predicted.x - start.x
            withAnimation(Self.pageAnimation) {
                // Through goToPage, which keeps keyboard focus on the new page.
                // Commit a long swipe by distance; a short one can turn by momentum.
                // A reversal can put those in opposite directions, so choose only one.
                if abs(dx) > w * 0.18 {
                    goToPage(currentPage + (dx < 0 ? 1 : -1))
                } else if abs(flick) > w * 0.5 {
                    goToPage(currentPage + (flick < 0 ? 1 : -1))
                }
                swipeOffset = 0
            }
            return
        }
        guard drag.active else { return }
        // The release may be beyond the last movement event. Recheck both the insertion
        // gap and any armed merge before committing to where the icon actually landed.
        drag.location = location
        updateTargets()
        drop()
    }

    /// Whether dragging empty space turns pages: not over a search, an open folder, a rename or
    /// the Keyboard Shortcuts panel.
    private var canPan: Bool { query.isEmpty && openFolder == nil && textEdit == nil && !showingShortcuts }

    /// Whether the pan under way can go on: nothing it can't pan over opened, and the page it
    /// moves is still the one it started on.
    private var panContinues: Bool { canPan && currentPage == drag.panPage }

    /// Ends a pan without turning the page; the rest of the gesture does nothing.
    private func abandonPan() {
        drag.panning = false
        guard swipeOffset != 0 else { return }
        withAnimation(Self.pageAnimation) { swipeOffset = 0 }
    }

    // MARK: Drag lifecycle

    private func beginItemDrag(at start: CGPoint) -> Bool {
        guard query.isEmpty, textEdit == nil, !showingShortcuts else { return false }
        var hit: UUID?
        var source = DragController.Source.page
        // Only start on the icon itself; elsewhere a drag swipes pages (or does nothing in a folder).
        // A little past the icon's edge, but short of its neighbours' gap, so a press between
        // icons still swipes.
        let reach = (openFolder == nil ? pageIconSize : folderIconSize) * 0.66
        func onIcon(_ local: CGPoint, _ center: CGPoint) -> Bool {
            abs(local.x - center.x) < reach && abs(local.y - center.y) < reach * 1.2
        }
        var center = CGPoint.zero
        if let folder = openFolder {
            let frame = drag.folderGridFrame
            let local = CGPoint(x: start.x - frame.minX, y: start.y - frame.minY)
            guard frame.contains(start), let cell = folderLayout.cellIndex(at: local) else { return false }
            let index = folderPage * FolderLayout.perPage(grid) + cell
            let c = iconCenter(cell, inFolder: true)
            guard folder.items.indices.contains(index), onIcon(local, c) else { return false }
            hit = folder.items[index].id
            source = .folder(folder.id)
            center = CGPoint(x: frame.minX + c.x, y: frame.minY + c.y)
        } else {
            let frame = drag.pagerFrame
            let local = CGPoint(x: start.x - frame.minX, y: start.y - frame.minY)
            guard frame.contains(start), let cell = pageLayout.cellIndex(at: local),
                  currentItems.indices.contains(cell) else { return false }
            let c = iconCenter(cell, inFolder: false)
            guard onIcon(local, c) else { return false }
            hit = currentItems[cell].id
            center = CGPoint(x: frame.minX + c.x, y: frame.minY + c.y)
        }
        guard let hit, let item = grid.item(hit) else { return false }
        // ⌥-dragged, outside edit mode: off the grid, to the Dock, a Finder window or another
        // app. The rest of this gesture is AppKit's.
        if NSEvent.modifierFlags.contains(.option), !editing, let url = fileURL(of: item), onDragOut(item, url) {
            drag.abandonedStart = start
            return true
        }
        // From an open folder only its own selected apps come along: the drop puts them back
        // in it, and items selected on the page would be pulled in (a folder dissolved).
        let pool = openFolder.map { Set($0.items.map(\.id)) }
        let ids = targets(for: hit).filter { pool?.contains($0) ?? true }
        drag.ids = ids
        drag.primary = item
        drag.source = source
        drag.location = start
        drag.grabOffset = CGSize(width: center.x - start.x, height: center.y - start.y)
        drag.edgeSide = 0
        drag.candidate = nil
        drag.mergeTarget = nil
        // The gap starts where the primary item was, among the remaining items.
        let siblings: [UUID] = openFolder?.itemIDs ?? currentItems.map(\.id)
        let before = siblings.prefix { $0 != hit }.filter { !ids.contains($0) }.count
        drag.gap = before
        withAnimation(Self.dragMotion(.spring(response: 0.25, dampingFraction: 0.8))) { drag.active = true }
        // Dragging several apps out of a folder can leave fewer pages than it had: don't stay
        // on one that is no longer shown (blank, with no page dot lit).
        if openFolder != nil {
            drag.sourceFolderPage = folderPage
            drag.sourceFolderFocus = focusIndex
            folderPage = min(folderPage, max(shownFolderPageCount - 1, 0))
        }
        // In the common modes: in the default mode alone it doesn't fire while the run loop
        // is in another (event tracking, a modal panel), and no dwell would ever complete.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.dragTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        drag.timer = timer
        return true
    }

    private var mergeAllowed: Bool {
        // Folders cannot go inside folders; apps and actions can.
        !drag.ids.contains { grid.item($0)?.folder != nil }
    }

    private func updateTargets() {
        let p = drag.iconCenter
        if case .folder = drag.source, openFolder != nil {
            if drag.folderPanelFrame.insetBy(dx: -12, dy: -12).contains(p) {
                updateFolderGap(p)
                return
            }
            // Dragged out of the folder: close it and continue on the page.
            closeFolder()
            drag.gap = nil
            drag.pendingGap = nil
            drag.edgeSide = 0
        }
        updatePageTargets(p)
    }

    /// As on a page, the gap waits for the pointer to settle (`dragTick` moves it), unless
    /// `immediately`: after a folder page flips, it follows the pointer straight away.
    private func updateFolderGap(_ p: CGPoint, immediately: Bool = false) {
        let frame = drag.folderGridFrame
        // Holding at the side of a folder with several pages flips its pages. The zone is
        // narrow and extends past the grid into the panel's margin. It stops short of an edge
        // icon's own slot (`edgeZone`), so a dense folder doesn't flip while one is held there.
        let edge = Self.edgeZone(min(36, frame.width * 0.05), cellWidth: folderLayout.cell.width)
        let side = p.x < frame.minX + edge ? -1 : (p.x > frame.maxX - edge ? 1 : 0)
        if side != drag.edgeSide {
            drag.edgeSide = side
            drag.edgeSince = Date()
        }
        let local = CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)
        guard let cell = folderLayout.cellIndex(at: local) else {
            drag.pendingGap = nil
            drag.edgeSide = 0
            return
        }
        let index = min(folderPage * FolderLayout.perPage(grid) + cell, remainingFolderItems().count)
        if index == drag.gap {
            drag.pendingGap = nil
        } else if immediately {
            drag.pendingGap = nil
            withAnimation(Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.66))) { drag.gap = index }
        } else if index != drag.pendingGap {
            drag.pendingGap = index
            drag.pendingGapSince = Date()
        }
    }

    /// How far in from the side of the grid holding a dragged icon flips the page: `preferred`,
    /// but ending `edgeSlotMargin` short of the centre of an icon in the first or last column.
    /// On a dense grid that centre is close to the side, and an icon picked up there (a drag
    /// moves it at least a few points) or aimed at that slot would otherwise flip page after
    /// page. Past the side of the grid always counts.
    nonisolated static func edgeZone(_ preferred: CGFloat, cellWidth: CGFloat) -> CGFloat {
        max(0, min(preferred, cellWidth / 2 - edgeSlotMargin))
    }
    nonisolated static let edgeSlotMargin: CGFloat = 16

    private func updatePageTargets(_ p: CGPoint) {
        let frame = drag.pagerFrame
        let local = CGPoint(x: p.x - frame.minX, y: p.y - frame.minY)
        let edge = Self.edgeZone(min(70, frame.width * 0.06), cellWidth: pageLayout.cell.width)
        let side = local.x < edge ? -1 : (local.x > frame.width - edge ? 1 : 0)
        if side != drag.edgeSide {
            drag.edgeSide = side
            drag.edgeSince = Date()
        }
        guard let cell = pageLayout.cellIndex(at: local) else {
            // Leaving the drop region also leaves its dwell targets. Otherwise the
            // timer can reorder or flip a page while the icon is above/below the grid.
            drag.pendingGap = nil
            drag.edgeSide = 0
            drag.candidate = nil
            if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
            return
        }
        let remaining = remainingItems(page: currentPage)
        let gap = drag.gap ?? remaining.count
        // Which item is displayed in this cell, given the gap shifts later items right.
        var shown: GridItem?
        if cell != gap {
            let r = cell < gap ? cell : cell - 1
            if remaining.indices.contains(r) { shown = remaining[r] }
        }
        let center = iconCenter(cell, inFolder: false)
        let radius = pageIconSize * 0.42
        let nearCenter = hypot(local.x - center.x, local.y - center.y) < radius
        if let shown, nearCenter, mergeAllowed {
            drag.pendingGap = nil
            if drag.candidate != shown.id {
                drag.candidate = shown.id
                drag.candidateSince = Date()
                if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
            }
            return
        }
        drag.candidate = nil
        if drag.mergeTarget != nil { withAnimation(Self.dragMotion(.easeOut(duration: 0.15))) { drag.mergeTarget = nil } }
        let newGap = min(cell, remaining.count)
        if newGap == drag.gap {
            drag.pendingGap = nil
        } else if newGap != drag.pendingGap {
            drag.pendingGap = newGap
            drag.pendingGapSince = Date()
        }
    }

    private func dragTick() {
        guard drag.active else { return }
        drag.settleTilt()
        let now = Date()
        if let g = drag.pendingGap, now.timeIntervalSince(drag.pendingGapSince) > Self.reorderDwell {
            drag.pendingGap = nil
            withAnimation(Self.dragMotion(.spring(response: 0.32, dampingFraction: 0.66))) { drag.gap = g }
            Haptics.perform(.alignment)
        }
        if let c = drag.candidate, drag.mergeTarget != c, now.timeIntervalSince(drag.candidateSince) > Self.mergeDwell {
            withAnimation(Self.dragMotion(.spring(response: 0.25, dampingFraction: 0.7))) { drag.mergeTarget = c }
            Haptics.perform(.levelChange)
        }
        guard drag.edgeSide != 0 else { return }
        // An icon in the edge column reaches into the edge zone: while the pointer rests on
        // one to merge, the edge dwell waits and starts over once it moves off.
        if drag.candidate != nil || drag.mergeTarget != nil {
            drag.edgeSince = now
            return
        }
        if let folder = openFolder {
            guard case .folder(folder.id) = drag.source, now.timeIntervalSince(drag.edgeSince) > Self.edgeDwell else { return }
            drag.edgeSince = now
            let pages = shownFolderPageCount
            let target = folderPage + drag.edgeSide
            guard target >= 0, target < pages else { return }
            // As with a page-dot click, keyboard focus must follow the page now shown.
            flipPage(target - folderPage)
            Haptics.perform(.generic)
            // The gap follows the pointer onto the new page.
            drag.pendingGap = nil
            updateFolderGap(drag.iconCenter, immediately: true)
            return
        }
        if now.timeIntervalSince(drag.edgeSince) > Self.edgeDwell {
            drag.edgeSince = now
            let target = currentPage + drag.edgeSide
            // Past the last page there is one empty page to drop onto.
            let last = grid.pages.count - (remainingItems(page: grid.pages.count - 1).isEmpty ? 1 : 0)
            guard target >= 0, target <= last else { return }
            drag.candidate = nil
            drag.mergeTarget = nil
            withAnimation(Self.pageAnimation) {
                currentPage = target
                drag.gap = nil
                drag.pendingGap = nil
            }
            Haptics.perform(.generic)
            // As `goToPage` does: focus past this page's end would make ← turn the page back.
            clampFocus()
        }
    }

    /// After a drop: the icon glides from where it was let go into its place, which stays empty
    /// until it's there, or shrinks into the folder it joined. None with Reduce Motion.
    private func land(_ item: GridItem?, count: Int, from: CGPoint, ids: [UUID], merged: UUID?, changed: Bool) {
        guard let item, isShown, Self.dragMotion(.default) != nil, let loc = grid.locate(item.id) else { return }
        let size = openFolder != nil ? folderIconSize : pageIconSize
        if let folder = openFolder, loc.folderIndex != nil {
            // Into its place in the open folder, when that's on the folder page shown.
            let perPage = FolderLayout.perPage(grid)
            guard let index = folder.itemIDs.firstIndex(of: item.id), index / perPage == folderPage else { return }
            let local = iconCenter(index - folderPage * perPage, inFolder: true)
            let frame = drag.folderGridFrame
            landing = Landing(item: item, count: count, from: from, to: CGPoint(x: frame.minX + local.x, y: frame.minY + local.y),
                              size: size, endScale: 1, hides: Set(ids))
        } else if openFolder == nil, loc.page == currentPage {
            // Onto the page: into the tile it now is, or the folder it went into.
            let index = loc.index
            let local = iconCenter(index, inFolder: false)
            let frame = drag.pagerFrame
            let into = loc.folderIndex != nil
            landing = Landing(item: item, count: count, from: from, to: CGPoint(x: frame.minX + local.x, y: frame.minY + local.y),
                              size: size, endScale: into ? 0.3 : 1, hides: into ? [] : Set(ids))
        } else {
            return
        }
        if merged != nil, changed {
            Haptics.perform(.levelChange)
            Sounds.play(.folder)
        } else if changed {
            Sounds.play(.drop)
        }
        if let l = landing {
            Landing.last = "\(l.item.title) from \(Int(l.from.x)),\(Int(l.from.y)) to \(Int(l.to.x)),\(Int(l.to.y)) scale \(l.endScale) hides \(l.hides.count)"
        }
        let id = landing?.id
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Landing.duration * 1000) + 40))
            if self?.landing?.id == id { self?.landing = nil }
        }
    }

    /// ⌘1…9 during a drag: show another page; the gap is found again there.
    func dragGoToPage(_ p: Int) {
        guard drag.active, openFolder == nil else { return }
        drag.candidate = nil
        drag.mergeTarget = nil
        drag.pendingGap = nil
        drag.gap = nil
        goToPage(p)
    }

    private func folderCount(_ g: Grid) -> Int {
        g.pages.reduce(0) { $0 + $1.items.filter { $0.folder != nil }.count }
    }

    private func drop() {
        let ids = drag.ids
        let before = grid
        let merged = drag.mergeTarget
        let released = drag.iconCenter
        let primary = drag.primary
        let count = ids.count
        defer {
            land(primary, count: count, from: released, ids: ids, merged: merged, changed: grid != before)
            if folderCount(grid) > folderCount(before) { celebrate(.folder) }
        }
        let page = currentPage
        // Emptying the source page removes it, which shifts later pages; follow the target by ID.
        let pageID = grid.pages.indices.contains(page) ? grid.pages[page].id : nil
        if let target = drag.mergeTarget, let targetItem = grid.item(target) {
            switch targetItem {
            case .folder(let f):
                // Apps dragged out of this folder and dropped back on it stay where they were,
                // rather than moving to its end as if newly added.
                let adding = ids.filter { !f.itemIDs.contains($0) }
                if !adding.isEmpty {
                    apply { g in g.removingEmptiedPages { $0.addToFolder(adding, folder: f.id) } }
                    showToast(String(localized: "Added to \(f.name)"))
                }
            case .app, .action:
                // An app or action dropped on an app or action: a new folder, named for the
                // apps' category ("New Folder" when there are none or they differ).
                let apps = ([target] + ids).compactMap { grid.item($0)?.app }
                let name = GridBuilder.folderName(for: apps.map { installedApp(for: $0) })
                apply { g in g.removingEmptiedPages { $0.group([target] + ids, name: name, anchor: target) } }
            }
        } else if case .folder(let fid) = drag.source, openFolderID == fid {
            let gap = drag.pendingGap ?? drag.gap ?? remainingFolderItems().count
            let shown = folderPage
            apply { $0.addToFolder(ids, folder: fid, at: gap) }
            // Stay on the folder page dropped onto, not the one the keyboard focus is on (the
            // drag can have left fewer pages); focus comes along, as turning a page brings it.
            if let f = openFolder {
                folderPage = min(shown, FolderLayout.pageCount(apps: f.items.count, grid: grid) - 1)
                keepFolderFocusOnShownPage()
            }
        } else {
            // A drop right after moving counts, even if the pointer hadn't settled yet. Released on
            // an icon before a merge armed, it takes that icon's slot, as just beside it would.
            let remaining = remainingItems(page: page)
            let shownGap = drag.gap ?? remaining.count
            let onIcon = drag.candidate.flatMap { id in remaining.firstIndex { $0.id == id } }
                .map { $0 < shownGap ? $0 : $0 + 1 }
            let gap = drag.pendingGap ?? onIcon ?? drag.gap ?? remaining.count
            apply { g in g.removingEmptiedPages { $0.move(ids, toPage: page, at: gap) } }
        }
        // The selection is done with once it was moved, or something was dropped on one of it.
        // An unselected app dragged alone, or a ⌘-click that slipped into a drag and landed
        // where it started, leaves it as it was.
        if grid != before && (!selection.isDisjoint(with: ids) || merged.map(selection.contains) == true) {
            selection.removeAll()
        }
        // Stay on the page dropped onto. A drop on the extra empty page created a new one;
        // find it through the dropped item.
        if let pageID, let i = grid.pages.firstIndex(where: { $0.id == pageID }) {
            currentPage = i
        } else if let first = ids.first, let loc = grid.locate(first) {
            currentPage = loc.page
        }
        currentPage = min(currentPage, grid.pages.count - 1)
    }
}
