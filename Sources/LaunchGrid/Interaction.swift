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
    var rowsInUseBelow: Int {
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
    var rowHeights: (hero: CGFloat, rest: CGFloat) {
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

    func rowTop(_ row: Int) -> CGFloat {
        guard hero else { return CGFloat(row) * cell.height }
        return row == 0 ? 0 : heroRowHeight + CGFloat(row - 1) * rowHeight
    }

    func height(ofRow row: Int) -> CGFloat { hero && row == 0 ? heroRowHeight : rowHeight }

    func row(at y: CGFloat) -> Int {
        guard hero else { return Int(y / cell.height) }
        return y < heroRowHeight ? 0 : 1 + Int((y - heroRowHeight) / max(rowHeight, 1))
    }
    var columns: Int { max(grid.columns, 1) }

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
