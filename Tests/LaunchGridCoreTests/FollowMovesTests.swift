import Foundation
import Testing
@testable import LaunchGridCore

@Suite struct FollowMovesTests {
    @Test func movingAScanFolderUpdatesItsAppsAndExclusions() {
        let root = "/Users/x/Tools", destination = "/Users/x/Utilities"
        let a = AppRef(bundleID: "com.test.a", path: root + "/A.app")
        let b = AppRef(bundleID: "com.test.b", path: root + "/Nested/B.app")
        let c = AppRef(bundleID: "com.test.c", path: root + "/C.app")
        let neighbour = AppRef(bundleID: "com.test.other", path: root + "-Other/D.app")
        var g = Grid(pages: [Page(items: [.app(a), .folder(Folder(name: "F", apps: [b])), .app(neighbour)])],
                     removedBundleIDs: [root + "/Excluded.app", "com.test.excluded"])
        g.recentlyPruned = [PrunedApp(app: c, prunedAt: Date(), pageID: g.pages[0].id, index: 2)]

        g.followMoves([root: destination])

        #expect(g.allApps.map(\.path) == [destination + "/A.app", destination + "/Nested/B.app", neighbour.path])
        #expect(g.allApps.map(\.id) == [a.id, b.id, neighbour.id])
        #expect(g.recentlyPruned.first?.app.path == destination + "/C.app")
        #expect(g.removedBundleIDs == [destination + "/Excluded.app", "com.test.excluded"])
    }

    @Test func folderMovesUseTheMostSpecificOriginalPathOnce() {
        let root = "/Users/x/Tools"
        let paths = [root + "/A.app", root + "/Nested/B.app", root + "/Nested/C.app"]
        var g = Grid(pages: [Page(items: paths.map { .app(AppRef(bundleID: nil, path: $0)) })])
        g.followMoves([root: "/Users/x/New", root + "/Nested": "/Users/x/Separate",
                       paths[2]: "/Users/x/Chosen.app", "/Users/x/New": "/Users/x/Elsewhere"])
        #expect(g.allApps.map(\.path) == ["/Users/x/New/A.app", "/Users/x/Separate/B.app", "/Users/x/Chosen.app"])
    }

    @Test func filesActionsOpenFollowTheirMovesOnPagesAndOffThem() {
        let shown = Action(name: "Notes", kind: .openFile(path: "/Users/x/Docs/notes.txt", appPath: "/Users/x/Apps/Editor.app"))
        let hidden = Action(name: "Plan", kind: .openFile(path: "/Users/x/plan.md", appPath: nil), showsOnGrid: false)
        let link = Action(name: "Link", kind: .openURL(template: "file:///Users/x/Docs/notes.txt"))
        var g = Grid(pages: [Page(items: [.action(shown), .action(link)])], hiddenActions: [hidden])
        g.followMoves(["/Users/x/Docs": "/Users/x/Archive", "/Users/x/Apps/Editor.app": "/Applications/Editor.app",
                       "/Users/x/plan.md": "/Users/x/Old/plan.md"])
        #expect(g.allActions.map(\.kind) == [
            .openFile(path: "/Users/x/Archive/notes.txt", appPath: "/Applications/Editor.app"),
            link.kind, // a link is the person's text, not a bookmarked file
            .openFile(path: "/Users/x/Old/plan.md", appPath: nil),
        ])
        #expect(g.allActions.map(\.id) == [shown.id, link.id, hidden.id])
    }

    @Test func actionPicturesFollowTheirMovesForEveryKindOfAction() {
        let file = Action(name: "Notes", icon: .image(path: "/Users/x/Pics/notes.png"),
                          kind: .openFile(path: "/Users/x/Docs/notes.txt", appPath: nil))
        let link = Action(name: "Link", icon: .image(path: "/Users/x/Pics/link.png"),
                          kind: .openURL(template: "https://example.com"))
        let hidden = Action(name: "Hidden", icon: .image(path: "/Users/x/Pics/hidden.png"),
                            kind: .openURL(template: "https://example.com"), showsOnGrid: false)
        let symbol = Action(name: "Symbol", icon: .symbol("star"), kind: .openURL(template: "https://example.com"))
        var g = Grid(pages: [Page(items: [.action(file), .folder(Folder(name: "F", items: [.action(link)])), .action(symbol)])],
                     hiddenActions: [hidden])
        g.followMoves(["/Users/x/Pics": "/Users/x/Pictures"])
        #expect(g.allActions.map(\.icon) == [
            .image(path: "/Users/x/Pictures/notes.png"),
            .image(path: "/Users/x/Pictures/link.png"),
            .symbol("star"),
            .image(path: "/Users/x/Pictures/hidden.png"),
        ])
        #expect(g.allActions.first?.kind == file.kind)
    }

    @Test func exclusionsFollowMovesWithoutChangingBundleIDs() {
        let a = "/Applications/A.app", b = "/Applications/B.app"
        var g = Grid(removedBundleIDs: [a, b, "com.test.excluded"])
        g.followMoves([a: b, b: "/Applications/C.app"])
        #expect(g.removedBundleIDs == [b, "/Applications/C.app", "com.test.excluded"],
                "each original path moves once, including when destinations overlap")
    }

    @Test func appsOnPagesInFoldersAndRecentlyPrunedFollowTheirMoves() {
        let (a, b, c, d) = (app("A"), app("B"), app("C"), app("D"))
        var g = Grid(pages: [Page(items: [.app(a), .folder(Folder(name: "F", apps: [b, c]))])])
        g.recentlyPruned = [PrunedApp(app: d, prunedAt: Date(), pageID: g.pages[0].id, index: 2)]
        let moves = [a.path: "/Users/x/A.app", c.path: "/Volumes/X/C.app", d.path: "/Users/x/D.app"]
        g.followMoves(moves)
        #expect(g.allApps.map(\.path) == ["/Users/x/A.app", b.path, "/Volumes/X/C.app"])
        #expect(g.allApps.map(\.id) == [a.id, b.id, c.id], "the same tiles")
        #expect(g.recentlyPruned.map(\.app.path) == ["/Users/x/D.app"])
    }
}
