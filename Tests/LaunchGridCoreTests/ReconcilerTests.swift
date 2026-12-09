import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

func installed(_ name: String, id: String? = nil, path: String? = nil, category: String? = nil) -> InstalledApp {
    InstalledApp(bundleID: id ?? "com.test.\(name.lowercased())", path: path ?? "/Applications/\(name).app",
                 name: name, category: category)
}

@Suite struct ReconcilerTests {
}

extension ReconcilerTests {
    @Test(arguments: (0...2).flatMap { page in [3, 6].map { (page, $0) } }, 0...2)
    func deletingAPageKeepsUpdatingAppsWithItsContents(configuration: (Int, Int), missingIndex: Int) {
        let (deletedPage, columns) = configuration
        let source = [installed("A"), installed("B"), installed("C")]
        let refs = source.map { $0.makeRef() }
        let other = [installed("Other0"), installed("Other1")]
        var pages = other.map { Page(items: [.app($0.makeRef())]) }
        let deleted = Page(title: "Deleted", items: refs.map(GridItem.app))
        pages.insert(deleted, at: deletedPage)
        var g = Grid(rows: 1, columns: columns, pages: pages)
        var expected = g
        expected.deletePage(deletedPage)
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let missing = source[missingIndex]
        _ = Reconciler.reconcile(&g, installed: source.filter { $0 != missing } + other, autoAdd: false,
                                pathExists: { $0 != missing.path }, now: now)

        g.deletePage(deletedPage)
        _ = Reconciler.reconcile(&g, installed: source + other, autoAdd: false, now: now + 5)

        #expect(g.pages.map(\.items) == expected.pages.map(\.items))
        #expect(!g.pages.contains { $0.id == deleted.id })
        #expect(g.recentlyPruned.isEmpty)
    }

    /// An app first on its page is away during an update while items are put at that page's
    /// front: it comes back behind them, where it would be had it stayed.
    @Test(arguments: [
        ("delete the page before", [["A", "B"], ["C", "D", "E"]], "C", 3, nil as String?),
        ("delete the first page before a titled one", [["A", "B"], ["C", "D"]], "C", 3, "titled"),
        ("delete a page that overflows", [["A", "B", "C"], ["D", "E"], ["F", "G"]], "F", 3, nil),
        ("resize", [["A", "B", "C", "D"], ["E", "F"]], "E", 4, nil),
        ("ungroup", [["A", "F", "D"], ["E", "G"]], "E", 3, nil),
        ("move onto a full page", [["A", "B", "C"], ["D", "E"], ["X"]], "D", 3, nil),
    ])
    func anUpdatingAppStaysBehindItemsPutBeforeIt(_ name: String, layout: [[String]], missingName: String,
                                                  columns: Int, flag: String?) throws {
        let source = layout.flatMap { $0 }.map { installed($0) }
        var pages = layout.map { names in Page(items: names.map { n in .app(source.first { $0.name == n }!.makeRef()) }) }
        if flag == "titled" { pages[1].title = "Work" }
        var g = Grid(rows: 1, columns: columns, pages: pages)
        if name == "ungroup" {
            g.pages[0].items[1] = .folder(Folder(name: "F", apps: [
                AppRef(bundleID: "com.test.x", path: "/Applications/X.app", name: "X"),
                AppRef(bundleID: "com.test.y", path: "/Applications/Y.app", name: "Y")]))
        }
        let all = source.filter { $0.name != "F" || name != "ungroup" }
            + (name == "ungroup" ? [installed("X"), installed("Y")] : [])
        func op(_ g: inout Grid) {
            switch name {
            case "resize": g.resize(rows: 1, columns: 3)
            case "ungroup": if case .folder(let f) = g.pages[0].items[1] { g.ungroup(f.id) }
            case "move onto a full page": g.move([g.pages[2].items[0].id], toPage: 0, at: 1)
            case "delete a page that overflows": g.deletePage(1)
            default: g.deletePage(0)
            }
        }
        var expected = g
        op(&expected)
        let missing = try #require(all.first { $0.name == missingName })
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: all.filter { $0 != missing }, autoAdd: false,
                                 pathExists: { $0 != missing.path }, now: now)
        op(&g)
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: now + 5)
        // In order; where pages break can differ, since more fit while one was away.
        #expect(g.pages.flatMap { $0.items.map(\.title) } == expected.pages.flatMap { $0.items.map(\.title) }, "\(name)")
        #expect(g.recentlyPruned.isEmpty)
    }

    /// An app away during an update goes back after its nearest remembered neighbour. A folder
    /// made on that neighbour or ungrouped in its place takes it in; a neighbour the user moves
    /// away (dragged, grouped onto another item, put in a folder) no longer counts.
    static let neighbourCases: [(String, [[String]], [[String]])] = [
        ("ungroup the folder before it", [["F(X,Y)", "A"]], [["X", "Y", "A"]]),
        ("ungroup the folder between", [["B", "F(X,Y)", "A"]], [["B", "X", "Y", "A"]]),
        ("group onto its neighbour", [["B", "P", "A", "Q"]], [["B", "New", "A"]]),
        ("group its neighbour onto another", [["B", "P", "A", "Q"]], [["B", "A", "New"]]),
        ("drag its neighbour to another page", [["B", "P", "A"], ["C"]], [["B", "A"], ["C", "P"]]),
        ("drag its only neighbour away", [["P", "A", "X"], ["C"]], [["A", "X"], ["C", "P"]]),
        ("move its neighbour on along the page", [["B", "P", "A", "D"]], [["B", "A", "D", "P"]]),
        ("add its neighbour to a folder", [["B", "P", "A", "G(Z)"]], [["B", "A", "G"]]),
    ]

    @Test(arguments: neighbourCases)
    func anUpdatingAppReturnsAfterTheNeighbourInItsPlace(_ name: String, layout: [[String]], expected: [[String]]) throws {
        var all: [InstalledApp] = []
        func item(_ spec: String) -> GridItem {
            if let open = spec.firstIndex(of: "(") {
                let members = spec[spec.index(after: open)..<spec.index(before: spec.endIndex)].split(separator: ",").map { installed(String($0)) }
                all += members
                return .folder(Folder(name: String(spec[..<open]), apps: members.map { $0.makeRef() }))
            }
            let app = installed(spec)
            all.append(app)
            return .app(app.makeRef())
        }
        var g = Grid(rows: 1, columns: 6, pages: layout.map { Page(items: $0.map(item)) })
        func id(_ title: String) throws -> UUID {
            try #require(g.pages.flatMap(\.items).first { $0.title == title }?.id)
        }
        let missing = try #require(all.first { $0.name == "A" })
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: all.filter { $0 != missing }, autoAdd: false,
                                 pathExists: { $0 != missing.path }, now: now)
        #expect(g.recentlyPruned.count == 1)
        switch name {
        case "ungroup the folder before it", "ungroup the folder between": g.ungroup(try id("F"))
        case "group onto its neighbour": g.group([try id("P"), try id("Q")], name: "New", anchor: try id("P"))
        case "group its neighbour onto another": g.group([try id("Q"), try id("P")], name: "New", anchor: try id("Q"))
        case "drag its neighbour to another page", "drag its only neighbour away":
            let p = try id("P")
            g.removingEmptiedPages { $0.move([p], toPage: 1, at: 1) }
        case "move its neighbour on along the page": g.move([try id("P")], toPage: 0, at: 2)
        case "add its neighbour to a folder": g.addToFolder([try id("P")], folder: try id("G"))
        default: Issue.record("unknown case \(name)")
        }
        _ = Reconciler.reconcile(&g, installed: all, autoAdd: false, now: now + 5)
        #expect(g.pages.map { $0.items.map(\.title) } == expected, "\(name)")
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test(arguments: [false, true], [3, 6].flatMap { columns in (0...2).map { (columns, $0) } })
    func deletingAPageKeepsSeveralUpdatingAppsInOrder(returnLastFirst: Bool, configuration: (Int, Int)) {
        let (columns, visibleIndex) = configuration
        let source = [installed("A"), installed("B"), installed("C")]
        let refs = source.map { $0.makeRef() }
        let other = [installed("Other0"), installed("Other1")]
        var g = Grid(rows: 1, columns: columns, pages: [
            Page(items: [.app(other[0].makeRef())]),
            Page(items: [.app(other[1].makeRef())]),
            Page(title: "Deleted", items: refs.map(GridItem.app)),
        ])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let visible = source[visibleIndex]
        let missing = source.filter { $0 != visible }
        _ = Reconciler.reconcile(&g, installed: [visible] + other, autoAdd: false,
                                pathExists: { $0 == visible.path || other.map(\.path).contains($0) }, now: now)
        g.deletePage(2)
        let first = missing[returnLastFirst ? 1 : 0]
        _ = Reconciler.reconcile(&g, installed: [first, visible] + other, autoAdd: false,
                                pathExists: { $0 == first.path || $0 == visible.path || other.map(\.path).contains($0) }, now: now + 5)
        _ = Reconciler.reconcile(&g, installed: source + other, autoAdd: false, now: now + 10)

        #expect(g.pages[0].items.map(\.title) == ["Other0"])
        #expect(g.allApps.filter { refs.map(\.id).contains($0.id) }.map(\.id) == refs.map(\.id))
        #expect(g.recentlyPruned.isEmpty)
    }

    /// Resizing or sorting while an app is away keeps page IDs but carries its neighbours to
    /// other pages; it comes back after the nearest one, wherever that went.
    @Test func anUpdatingAppFollowsNeighboursMovedToAnotherPageByAResize() {
        let source = ["A", "B", "C", "D"].map { installed($0) }
        var g = Grid(rows: 1, columns: 4, pages: [Page(items: source.map { .app($0.makeRef()) })])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: Array(source.prefix(3)), autoAdd: false,
                                 pathExists: { $0 != source[3].path }, now: now)
        g.resize(rows: 1, columns: 2)
        _ = Reconciler.reconcile(&g, installed: source, autoAdd: false, now: now + 5)
        #expect(g.pages.map { $0.items.map(\.title) } == [["A", "B"], ["C", "D"]])
        #expect(g.recentlyPruned.isEmpty)
    }

    /// The clock stepping back while an app updates (a correction after sleep) doesn't lose
    /// its place: it comes back to its slot, not dropped for good.
    @Test func anUpdatingAppComesBackAfterTheClockStepsBack() {
        let source = ["A", "B", "C"].map { installed($0) }
        var g = Grid(rows: 1, columns: 4, pages: [Page(items: source.map { .app($0.makeRef()) })])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: [source[0], source[2]], autoAdd: false,
                                 pathExists: { $0 != source[1].path }, now: now)
        #expect(g.recentlyPruned.count == 1)
        _ = Reconciler.reconcile(&g, installed: source, autoAdd: false, now: now - 120)
        #expect(g.pages.map { $0.items.map(\.title) } == [["A", "B", "C"]])
        #expect(g.recentlyPruned.isEmpty)
        #expect(!Reconciler.isRecent(now + Reconciler.restoreWindow + 1, now: now), "a record far ahead is damaged")
    }

    @Test func anUpdatingAppFollowsNeighboursMovedToAnotherPageByASort() {
        let source = ["A", "B", "C", "D"].map { installed($0) }
        func item(_ name: String) -> GridItem { .app(source.first { $0.name == name }!.makeRef()) }
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [item("D"), item("C")]), Page(items: [item("B"), item("A")])])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        let missing = source[2]
        _ = Reconciler.reconcile(&g, installed: source.filter { $0 != missing }, autoAdd: false,
                                 pathExists: { $0 != missing.path }, now: now)
        g.sortEverything()
        _ = Reconciler.reconcile(&g, installed: source, autoAdd: false, now: now + 5)
        #expect(g.pages.map { $0.items.map(\.title) } == [["A", "B"], ["D", "C"]])
    }

    @Test func aMissingExcludedCopyDoesNotExcludeAnExistingCaseVariant() {
        let gone = installed("Editor", id: "com.test.editor")
        let kept = installed("editor", id: gone.bundleID)
        let keptRef = kept.makeRef()
        var g = Grid(pages: [Page(items: [.app(keptRef)])], removedBundleIDs: [gone.path])

        _ = Reconciler.reconcile(&g, installed: [kept], autoAdd: true,
                                pathExists: { $0 == kept.path }, wasInstalledBefore: { _ in true })

        #expect(g.allApps == [keptRef])
        #expect(g.removedBundleIDs == [gone.path])
        #expect(!g.isExcluded(kept))
        _ = Reconciler.reconcile(&g, installed: [gone, kept], autoAdd: true)
        #expect(g.allApps == [keptRef], "the excluded copy must stay out when its update finishes")
    }

    @Test(arguments: [false, true])
    func aMissingTileDoesNotBecomeAnExcludedCaseVariant(hasPreviousScan: Bool) {
        let gone = installed("Editor", id: "com.test.editor")
        let excluded = installed("editor", id: gone.bundleID)
        let ref = gone.makeRef()
        var g = Grid(pages: [Page(items: [.app(ref)])], removedBundleIDs: [excluded.path])

        _ = Reconciler.reconcile(&g, installed: [excluded], autoAdd: true,
                                pathExists: { $0 == excluded.path }, wasInstalledBefore: { _ in hasPreviousScan })

        #expect(g.allApps.isEmpty)
        #expect(g.recentlyPruned.map(\.app) == [ref])
        #expect(g.isExcluded(excluded))
    }

    @Test func aMissingTileDoesNotClaimAnExistingCaseVariantWithoutATile() {
        let gone = installed("Editor", id: "com.test.editor")
        let kept = installed("editor", id: gone.bundleID)
        let ref = gone.makeRef()
        var g = Grid(pages: [Page(items: [.app(ref)])])

        _ = Reconciler.reconcile(&g, installed: [kept], autoAdd: false,
                                pathExists: { $0 == kept.path }, wasInstalledBefore: { _ in true })

        #expect(g.allApps.isEmpty)
        #expect(g.recentlyPruned.map(\.app) == [ref])
    }

    @Test(arguments: [false, true])
    func aDeletedCopyCannotClaimAnotherCopyThroughCaseFolding(goneFirst: Bool) {
        let gone = installed("Editor", id: "com.test.editor", path: "/Tools/Editor.app")
        let kept = installed("editor", id: "com.test.editor", path: "/Tools/editor.app")
        let goneRef = gone.makeRef()
        var keptRef = kept.makeRef()
        keptRef.displayName = "Work Editor"
        let folder = Folder(name: "Work", apps: [keptRef])
        let items: [GridItem] = goneFirst ? [.app(goneRef), .folder(folder)] : [.folder(folder), .app(goneRef)]
        var g = Grid(pages: [Page(items: items)])

        let report = Reconciler.reconcile(&g, installed: [kept], autoAdd: true,
                                         pathExists: { $0 == kept.path })

        #expect(g.folder(folder.id)?.apps == [keptRef])
        #expect(g.allApps.map(\.id) == [keptRef.id])
        #expect(g.recentlyPruned.map(\.app.id) == [goneRef.id])
        #expect(report.duplicatesDropped == 0)

        // If this was an update, both copies return with their own identities and layout.
        let restored = Reconciler.reconcile(&g, installed: [gone, kept], autoAdd: true)
        #expect(g.pages[0].items == items)
        #expect(restored.restored == [gone.name])
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test(arguments: [false, true], [false, true])
    func aMovedFolderReturnsAtItsNewLocationAfterItsAppsUpdate(emptyDestination: Bool, returnLastFirst: Bool) {
        let a = installed("A"), b = installed("B"), sentinel = installed("Other")
        let folder = Folder(name: "Work", apps: [a.makeRef(), b.makeRef()])
        let sentinelRef = sentinel.makeRef()
        var g = Grid(pages: [Page(items: [.folder(folder), .app(sentinelRef)]),
                            Page(title: "Destination")])
        let destinationID = g.pages[1].id
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: [b, sentinel], autoAdd: false,
                                pathExists: { $0 != a.path }, now: now)
        g.move([folder.id], toPage: 1, at: 0)
        if !emptyDestination { g.move([sentinelRef.id], toPage: 1, at: 0) }
        let expected = g.pages

        // The folder's last visible app disappears after the user moved it.
        _ = Reconciler.reconcile(&g, installed: [sentinel], autoAdd: false,
                                pathExists: { $0 == sentinel.path }, now: now + 5)
        let first = returnLastFirst ? b : a
        _ = Reconciler.reconcile(&g, installed: [first, sentinel], autoAdd: false,
                                pathExists: { $0 == first.path || $0 == sentinel.path }, now: now + 10)
        _ = Reconciler.reconcile(&g, installed: [a, b, sentinel], autoAdd: false, now: now + 15)

        #expect(g.pages.map(\.id) == expected.map(\.id))
        #expect(g.pages.map(\.title) == expected.map(\.title))
        #expect(g.pages.first { $0.id == destinationID }?.items.map(\.id)
                == expected.first { $0.id == destinationID }?.items.map(\.id))
        #expect(g.folder(folder.id)?.apps.map(\.id) == folder.apps.map(\.id))
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test(arguments: [false, true])
    func ungroupingAPartlyRestoredFolderIsRespectedWhenTheRestReturn(returnLastFirst: Bool) {
        let a = installed("A"), b = installed("B"), sentinel = installed("Other")
        let folder = Folder(name: "Folder", apps: [a.makeRef(), b.makeRef()])
        var g = Grid(pages: [Page(items: [.folder(folder), .app(sentinel.makeRef())])])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: [sentinel], autoAdd: false,
                                pathExists: { $0 == sentinel.path }, now: now)
        let first = returnLastFirst ? b : a
        _ = Reconciler.reconcile(&g, installed: [first, sentinel], autoAdd: false,
                                pathExists: { $0 == first.path || $0 == sentinel.path }, now: now + 5)
        g.ungroup(folder.id)

        let report = Reconciler.reconcile(&g, installed: [a, b, sentinel], autoAdd: false, now: now + 10)

        #expect(g.folder(folder.id) == nil)
        #expect(g.pages.flatMap(\.items).allSatisfy { $0.app != nil })
        #expect(Set(folder.apps.map(\.id)).isSubset(of: Set(g.allApps.map(\.id))))
        #expect(Set(g.allApps.map(\.path)) == Set([a.path, b.path, sentinel.path]))
        #expect(report.restored.count == 1)
    }

    @Test(arguments: [false, true])
    func deletingAPartlyRestoredPageIsRespectedWhenTheRestReturn(returnLastFirst: Bool) {
        let a = installed("A"), b = installed("B"), sentinel = installed("Other")
        let page = Page(title: "Temporary", items: [.app(a.makeRef()), .app(b.makeRef())])
        var g = Grid(pages: [Page(items: [.app(sentinel.makeRef())]), page])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: [sentinel], autoAdd: false,
                                pathExists: { $0 == sentinel.path }, now: now)
        let first = returnLastFirst ? b : a
        _ = Reconciler.reconcile(&g, installed: [first, sentinel], autoAdd: false,
                                pathExists: { $0 == first.path || $0 == sentinel.path }, now: now + 5)
        g.deletePage(1)

        let report = Reconciler.reconcile(&g, installed: [a, b, sentinel], autoAdd: false, now: now + 10)

        #expect(g.pages.count == 1)
        #expect(!g.pages.contains { $0.id == page.id })
        #expect(Set(g.allApps.map(\.path)) == Set([a.path, b.path, sentinel.path]))
        #expect(report.restored.count == 1)
    }
}
