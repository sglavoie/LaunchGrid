import Foundation
import Testing
@testable import LaunchGridCore

func action(_ name: String, showsOnGrid: Bool = true, kind: ActionKind? = nil) -> Action {
    Action(name: name, kind: kind ?? .openURL(template: "https://example.com/\(name.lowercased())"), showsOnGrid: showsOnGrid)
}

@Suite struct ActionTests {
    static let kinds: [ActionKind] = [
        .openURL(template: "https://github.com/search?q={query}"),
        .openFile(path: "/Users/x/notes.md", appPath: "/Applications/TextEdit.app"),
        .openFile(path: "/Users/x", appPath: nil),
        .shortcut(name: "Make GIF", input: "clipboard"),
        .shortcut(name: "Plain", input: nil),
        .shell(command: "make -C ~/src", runMode: .terminal, workingDirectory: "/tmp", timeoutSeconds: 30),
        .shell(command: "true", runMode: .background, workingDirectory: nil, timeoutSeconds: nil),
        .userScript(fileName: "sync.sh", arguments: ["--fast", "{query}"], runMode: .background),
    ]

    @Test func keywordsAreTrimmedLowercasedAndDeduplicated() {
        var a = Action(name: "GitHub", keywords: [" GH ", "gh", "", "Git"], kind: Self.kinds[0])
        #expect(a.keywords == ["gh", "git"])
        a.keywords = ["Hub", "hub ", "  "]
        #expect(a.keywords == ["hub"])
    }

    @Test func eachKindHasItsDefaultSymbol() {
        #expect(Self.kinds.map { Action(name: "x", kind: $0).icon } == [
            .symbol("link"), .symbol("doc"), .symbol("doc"), .symbol("square.stack.3d.up"),
            .symbol("square.stack.3d.up"), .symbol("terminal"), .symbol("terminal"), .symbol("scroll"),
        ])
    }

    @Test func everyKindAndIconRoundTripsThroughGridStore() throws {
        let icons: [ActionIcon?] = [nil, .symbol("star"), .emoji("🚀"), .image(path: "/Users/x/i.png")]
        let actions = Self.kinds.enumerated().map { i, kind in
            Action(name: "A\(i)", keywords: ["k\(i)"], icon: icons[i % icons.count], kind: kind)
        }
        let hidden = Action(name: "Hidden", kind: Self.kinds[3], showsOnGrid: false)
        let grid = Grid(rows: 3, columns: 4, pages: [Page(items: [.app(app("A"))] + actions.map(GridItem.action))],
                        hiddenActions: [hidden])
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        try store.save(grid)
        let loaded = try store.load()
        #expect(loaded.pages.map(\.items) == grid.pages.map(\.items))
        #expect(loaded.hiddenActions == [hidden])
        #expect(loaded.allApps.map(\.name) == ["A"])
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.url)) as? [String: Any])
        #expect(json["version"] as? Int == 2)
    }

    @Test func aLayoutWithoutActionsOmitsHiddenActionsButSavesAsVersion2() throws {
        let data = try GridStore.encode(Grid(pages: [Page(items: [.app(app("A"))])]))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["hiddenActions"] == nil)
        #expect(json["version"] as? Int == 2)
    }

    @Test func aVersion1FileStillLoads() throws {
        let json = #"{"version": 1, "rows": 2, "columns": 2, "pages": [{"items": [{"type": "app", "app": {"path": "/Applications/A.app"}}, {"type": "folder", "folder": {"name": "F", "apps": [{"path": "/Applications/B.app"}]}}]}]}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(skipped == 0)
        #expect(grid.allApps.map(\.name) == ["A", "B"])
        #expect(grid.allActions.isEmpty)
        #expect(grid.version == 2, "saving writes the current format")
    }

    @Test func aBuildThatOnlyKnowsVersion1RejectsALayoutWithActions() throws {
        let data = try GridStore.encode(Grid(pages: [Page(items: [.action(action("GitHub"))])]))
        #expect(throws: GridFileError.self) { try GridStore.decodeCountingSkipped(data, knownVersion: 1) }
        do {
            _ = try GridStore.decodeCountingSkipped(data, knownVersion: 1)
        } catch GridFileError.unsupportedVersion(let v) {
            #expect(v == 2)
        }
        #expect(try GridStore.decodeCountingSkipped(data).grid.allActions.map(\.name) == ["GitHub"])
    }

    @Test func lenientDecodingFillsDefaultsAndSkipsUnknownKinds() throws {
        let json = #"""
        {"version": 2, "pages": [{"items": [
            {"type": "action", "action": {"name": "Min", "kind": {"type": "shell", "command": "ls"}}},
            {"type": "action", "action": {"name": "Future", "kind": {"type": "teleport", "where": "moon"}}},
            {"type": "action", "action": {"name": "BadIcon", "icon": {"type": "hologram"}, "keywords": [" A ", "a"], "kind": {"type": "shortcut", "name": "S"}}},
            {"type": "app", "app": {"path": "/Applications/A.app"}}
        ]}], "hiddenActions": [
            {"name": "H", "showsOnGrid": false, "kind": {"type": "openURL", "template": "x://"}},
            {"name": "NoKind"}
        ]}
        """#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(skipped == 2)
        let actions = grid.allActions
        #expect(actions.map(\.name) == ["Min", "BadIcon", "H"])
        #expect(actions[0].keywords == [])
        #expect(actions[0].showsOnGrid)
        #expect(actions[0].icon == .symbol("terminal"))
        #expect(actions[0].kind == .shell(command: "ls", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        #expect(actions[1].icon == .symbol("square.stack.3d.up"))
        #expect(actions[1].keywords == ["a"])
        #expect(grid.hiddenActions.map(\.name) == ["H"])
    }

    @Test func anActionsOnlyFileWithOneBadEntryStillLoads() throws {
        let json = #"{"version": 2, "pages": [{"items": [{"type": "action", "action": {"name": "Ok", "kind": {"type": "openURL", "template": "x://"}}}, {"type": "action", "action": {"name": "Bad"}}]}]}"#
        let (grid, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(skipped == 1)
        #expect(grid.allActions.map(\.name) == ["Ok"])
    }

    @Test func repeatedActionIDsAreFreshened() throws {
        let a = action("A")
        var b = action("B", showsOnGrid: false)
        b.id = a.id
        let data = try GridStore.encode(Grid(pages: [Page(items: [.action(a), .action(a)])], hiddenActions: [b]))
        let grid = try GridStore.decode(data)
        let ids = grid.allActions.map(\.id)
        #expect(ids.count == 3)
        #expect(Set(ids).count == 3)
    }

    @Test func lookupCoversActionsOnPagesAndHidden() {
        let shown = action("Shown"), hidden = action("Hidden", showsOnGrid: false)
        let g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A")), .action(shown)])], hiddenActions: [hidden])
        #expect(g.locate(shown.id) == ItemLocation(page: 0, index: 1))
        #expect(g.locate(hidden.id) == nil, "locate only finds items on a page")
        #expect(g.locateAction(shown.id) == .page(ItemLocation(page: 0, index: 1)))
        #expect(g.locateAction(hidden.id) == .hidden(index: 0))
        #expect(g.locateAction(g.allApps[0].id) == nil)
        #expect(g.item(shown.id) == .action(shown))
        #expect(g.item(hidden.id) == .action(hidden))
        #expect(g.allActions == [shown, hidden])
        #expect(g.allApps.map(\.name) == ["A"])
        #expect(GridItem.action(shown).apps.isEmpty)
        #expect(GridItem.action(shown).title == "Shown")
    }

    @Test func searchItemsCoverAppsFolderContentsAndActions() {
        let shown = action("Shown"), hidden = action("Hidden", showsOnGrid: false)
        let g = Grid(rows: 1, columns: 4, pages: [
            Page(items: [.app(app("A")), .folder(Folder(name: "F", apps: [app("B"), app("C")])), .action(shown)]),
        ], hiddenActions: [hidden])
        #expect(g.allSearchItems.map(\.title) == ["A", "B", "C", "Shown", "Hidden"])
    }

    @Test func renameSetsAnActionsName() {
        let shown = action("Shown"), hidden = action("Hidden", showsOnGrid: false)
        var g = Grid(pages: [Page(items: [.action(shown)])], hiddenActions: [hidden])
        g.rename(shown.id, to: "  Renamed ")
        g.rename(hidden.id, to: "Secret")
        g.rename(hidden.id, to: "   ")
        #expect(g.allActions.map(\.name) == ["Renamed", "Secret"])
    }

    @Test func removingActionsLeavesExclusionsAlone() {
        let shown = action("Shown"), hidden = action("Hidden", showsOnGrid: false)
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("A")), .action(shown)])], hiddenActions: [hidden])
        g.remove([shown.id, hidden.id])
        #expect(g.allActions.isEmpty)
        #expect(g.removedBundleIDs.isEmpty)
        #expect(g.allApps.map(\.name) == ["A"])
    }

    @Test func addActionGoesToThePagesFreeSlotElseTheFirstFreeOneOrHidden() {
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("X"))]), Page(items: [.app(app("Y"))]),
                                                  Page(items: [.app(app("Z")), .app(app("W"))])])
        g.addAction(action("OnSecond"), page: 1)
        #expect(g.pages.map(titles) == [["X"], ["Y", "OnSecond"], ["Z", "W"]])
        g.addAction(action("Full"), page: 2) // that page is full: the grid's first free slot
        #expect(g.pages.map(titles) == [["X", "Full"], ["Y", "OnSecond"], ["Z", "W"]])
        g.addAction(action("NoPage"), page: 9)
        #expect(g.pages.map(titles) == [["X", "Full"], ["Y", "OnSecond"], ["Z", "W"], ["NoPage"]])
        let hidden = action("Hidden", showsOnGrid: false)
        g.addAction(hidden, page: 0)
        #expect(g.hiddenActions == [hidden])
        #expect(g.pages.count == 4)
        var renamed = hidden
        renamed.name = "Again"
        g.addAction(renamed) // an action already there is updated, not added twice
        #expect(g.hiddenActions == [renamed])
    }

    @Test func updateActionReplacesInPlaceAndMovesBetweenPageAndHidden() {
        let a = action("A")
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("X")), .action(a)]), Page(items: [.app(app("Y"))])])
        var edited = a
        edited.name = "Edited"
        edited.keywords = ["e"]
        g.updateAction(edited)
        #expect(g.pages[0].items[1] == .action(edited))

        edited.showsOnGrid = false
        g.updateAction(edited)
        #expect(g.pages.map(titles) == [["X"], ["Y"]])
        #expect(g.hiddenActions == [edited])

        g.updateAction(edited) // unchanged, stays hidden
        #expect(g.hiddenActions == [edited])

        edited.showsOnGrid = true
        g.updateAction(edited)
        #expect(g.hiddenActions.isEmpty)
        #expect(g.pages.map(titles) == [["X", "Edited"], ["Y"]], "back in the first free slot")

        let before = g
        g.updateAction(action("Unknown"))
        #expect(g == before)
    }

    /// A file whose "showsOnGrid" disagrees with where an action is: where it is wins, so
    /// Settings' checkbox shows what the grid does.
    @Test func loadingSetsShowOnGridFromWhereAnActionIs() throws {
        let json = #"""
        {"version":2,"rows":2,"columns":2,"pages":[{"items":[
          {"type":"action","action":{"name":"Page","kind":{"type":"openURL","template":"x"},"showsOnGrid":false}},
          {"type":"folder","folder":{"name":"F","items":[
            {"type":"app","app":{"path":"/Applications/A.app","name":"A"}},
            {"type":"action","action":{"name":"Inside","kind":{"type":"openURL","template":"y"},"showsOnGrid":false}}]}}]}],
         "hiddenActions":[{"name":"Hidden","kind":{"type":"openURL","template":"z"},"showsOnGrid":true}]}
        """#
        let (g, skipped) = try GridStore.decodeCountingSkipped(Data(json.utf8))
        #expect(skipped == 0)
        let flags = Dictionary(uniqueKeysWithValues: g.allActions.map { ($0.name, $0.showsOnGrid) })
        #expect(flags == ["Page": true, "Inside": true, "Hidden": false])
    }

    @Test(arguments: FolderPlacement.allCases)
    func sortingOrdersActionsByTitleAmongApps(placement: FolderPlacement) {
        var g = Grid(rows: 1, columns: 5, pages: [Page(items: [
            .app(app("D")), .action(action("B")), .folder(Folder(name: "C", apps: [app("Z")])), .app(app("A")), .action(action("E")),
        ])])
        var page = g
        page.sortPage(0, folders: placement)
        g.sortEverything(folders: placement)
        let expected: [String] = switch placement {
        case .first: ["C", "A", "B", "D", "E"]
        case .last: ["A", "B", "D", "E", "C"]
        case .mixed: ["A", "B", "C", "D", "E"]
        }
        #expect(titles(page.pages[0]) == expected)
        #expect(titles(g.pages[0]) == expected)
    }

    @Test func hidingAnActionRemovesThePageItEmpties() {
        var a = action("A")
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.app(app("X"))]), Page(items: [.action(a)]), Page()])
        a.showsOnGrid = false
        g.updateAction(a)
        #expect(g.pages.map(titles) == [["X"], []], "the emptied page goes; one already empty stays")
        #expect(g.hiddenActions == [a])
    }

    @Test func groupingAndAddingToAFolderTakeActionsAlong() throws {
        let act = action("Act"), other = action("Other"), hidden = action("Hidden", showsOnGrid: false)
        var g = Grid(rows: 1, columns: 6, pages: [Page(items: [
            .app(app("A")), .action(act), .app(app("B")), .folder(Folder(name: "F", apps: [app("C")])), .action(other),
        ])], hiddenActions: [hidden])
        let ids = g.pages[0].items.map(\.id)
        // Anchored on the action: the folder goes where it was, with the members in visual order.
        let grouped = g.group([ids[1], ids[0], ids[2], hidden.id], name: "G", anchor: ids[1])
        let folderID = try #require(grouped)
        #expect(titles(g.pages[0]) == ["G", "F", "Other"])
        #expect(g.folder(folderID)?.items.map(\.title) == ["A", "Act", "B"])
        #expect(g.folder(folderID)?.apps.map(\.name) == ["A", "B"], "apps keep their app-only meaning")
        #expect(g.hiddenActions == [hidden], "a search-only action has no slot to group")
        #expect(g.allApps.map(\.name) == ["A", "B", "C"])

        // An action alone makes a folder too, as dropping one action on another does.
        g.addToFolder([other.id], folder: ids[3], at: 0)
        #expect(titles(g.pages[0]) == ["G", "F"])
        #expect(g.folder(ids[3])?.items.map(\.title) == ["Other", "C"])

        // Found where it is, as itself.
        let loc = try #require(g.locate(act.id))
        #expect(loc == ItemLocation(page: 0, index: 0, folderIndex: 1))
        #expect(g.item(act.id) == .action(act))
        #expect(g.locateAction(act.id) == .page(loc))
        #expect(g.folder(containing: act.id)?.id == folderID)
        #expect(g.allActions.map(\.name) == ["Act", "Other", "Hidden"])
        #expect(g.allSearchItems.map(\.title) == ["A", "Act", "B", "Other", "C", "Hidden"])
    }

    @Test func groupingOnlyActionsMakesAFolder() throws {
        let a = action("A"), b = action("B")
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(app("X")), .action(a), .action(b)])])
        let grouped = g.group([b.id, a.id], name: "Links", anchor: b.id)
        let id = try #require(grouped)
        #expect(titles(g.pages[0]) == ["X", "Links"])
        #expect(g.folder(id)?.items == [.action(a), .action(b)])
        #expect(g.folder(id)?.apps.isEmpty == true)
    }

    @Test func ungroupingAMixedFolderPutsEveryMemberBackInOrder() throws {
        let act = action("Act")
        let folder = Folder(name: "F", items: [.app(app("A")), .action(act), .app(app("B"))])
        var g = Grid(rows: 1, columns: 4, pages: [Page(items: [.app(app("X")), .folder(folder), .app(app("Y"))])])
        g.ungroup(folder.id)
        #expect(titles(g.pages[0]) == ["X", "A", "Act", "B"])
        #expect(titles(g.pages[1]) == ["Y"], "what no longer fits spills onward")
        #expect(g.pages[0].items[2] == .action(act))
    }

    @Test func aFolderWithOnlyActionsLeftStaysAndAnEmptyOneGoes() {
        let act = action("Act")
        let folder = Folder(name: "F", items: [.app(app("A")), .action(act)])
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.folder(folder), .app(app("X"))])])
        let a = folder.apps[0].id
        g.removingEmptiedPages { $0.move([a], toPage: 0, at: 2) }
        #expect(titles(g.pages[0]) == ["F", "X", "A"])
        #expect(g.folder(folder.id)?.items == [.action(act)])
        // Dragging the action out of its folder empties it, and the folder goes.
        g.removingEmptiedPages { $0.move([act.id], toPage: 0, at: 0) }
        #expect(titles(g.pages[0]) == ["Act", "X", "A"])
        #expect(g.folder(folder.id) == nil)
    }

    @Test func movingAnActionWithinItsFolderReordersIt() {
        let act = action("Act")
        let folder = Folder(name: "F", items: [.app(app("A")), .app(app("B")), .action(act)])
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.folder(folder)])])
        // As a drop at a gap in the open folder does: the gap counts the remaining members.
        g.addToFolder([act.id], folder: folder.id, at: 0)
        #expect(g.folder(folder.id)?.items.map(\.title) == ["Act", "A", "B"])
        g.addToFolder([folder.apps[0].id], folder: folder.id, at: 2)
        #expect(g.folder(folder.id)?.items.map(\.title) == ["Act", "B", "A"])
    }

    @Test func renamingUpdatingAndRemovingAnActionInAFolder() {
        let act = action("Act")
        let folder = Folder(name: "F", items: [.app(app("A")), .action(act)])
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.folder(folder)])])
        g.rename(act.id, to: "  Renamed ")
        #expect(g.item(act.id)?.title == "Renamed")
        g.rename(act.id, to: " ")
        #expect(g.item(act.id)?.title == "Renamed", "an action's name can't be blank")
        g.rename(folder.id, to: "Dev")
        #expect(g.folder(folder.id)?.name == "Dev")

        var edited = act
        edited.name = "Edited"
        edited.keywords = ["ed"]
        g.updateAction(edited)
        #expect(g.folder(folder.id)?.items == [.app(folder.apps[0]), .action(edited)], "edited where it is")

        // Made search-only, it leaves the folder for hiddenActions.
        edited.showsOnGrid = false
        g.updateAction(edited)
        #expect(g.folder(folder.id)?.items == [.app(folder.apps[0])])
        #expect(g.hiddenActions == [edited])

        g.addToFolder([edited.id], folder: folder.id)
        #expect(g.hiddenActions == [edited], "a search-only action stays search-only")
        g.remove([folder.id])
        #expect(g.allActions == [edited])
        #expect(g.pages.flatMap(\.items).isEmpty)
    }

    @Test func followingMovesReachesFileActionsInFolders() {
        let file = action("Notes", kind: .openFile(path: "/Users/me/Notes.txt", appPath: "/Applications/Ed.app"))
        var g = Grid(rows: 1, columns: 2, pages: [Page(items: [.folder(Folder(name: "F", items: [.app(app("A")), .action(file)]))])])
        g.followMoves(["/Users/me/Notes.txt": "/Users/me/Docs/Notes.txt", "/Applications/Ed.app": "/Applications/Editor.app"])
        #expect(g.allActions.first?.kind == .openFile(path: "/Users/me/Docs/Notes.txt", appPath: "/Applications/Editor.app"))
    }

    @Test func reviewFlagsAndCommandRemovalReachActionsInFolders() {
        let cmd = action("Cmd", kind: .shell(command: "rm -rf ~/x", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        let g = Grid(rows: 1, columns: 2, pages: [Page(items: [.folder(Folder(name: "F", items: [.app(app("A")), .action(cmd)]))])])
        #expect(g.hasCommands)
        #expect(g.actionReview.map(\.action.id) == [cmd.id])
        let stripped = g.removingCommands()
        #expect(stripped.allActions.first?.kind == .shell(command: "", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        #expect(stripped.allActions.first?.needsReview == true)
        #expect(g.applyingReview(.keepForReview).allActions.allSatisfy { $0.needsReview })
        #expect(g.applyingReview(.removeRunnable).allActions.isEmpty)
        #expect(g.applyingReview(.removeRunnable).allApps.map(\.name) == ["A"])
    }
}

@Suite struct FolderCodingTests {
    let act = action("Act")

    func folderJSON(_ folder: Folder) throws -> [String: Any] {
        let data = try JSONEncoder().encode(folder)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func anAppOnlyFolderAlsoWritesTheOlderAppsKey() throws {
        let folder = Folder(name: "F", apps: [app("A"), app("B")])
        let json = try folderJSON(folder)
        #expect((json["apps"] as? [Any])?.count == 2)
        #expect((json["items"] as? [Any])?.count == 2)
        let data = try JSONEncoder().encode(folder)
        #expect(try JSONDecoder().decode(Folder.self, from: data) == folder)
    }

    @Test func aMixedFolderWritesOnlyItems() throws {
        let folder = Folder(name: "F", items: [.app(app("A")), .action(act)])
        let json = try folderJSON(folder)
        #expect(json["apps"] == nil)
        let items = try #require(json["items"] as? [[String: Any]])
        #expect(items.map { $0["type"] as? String } == ["app", "action"])
        let decoded = try JSONDecoder().decode(Folder.self, from: JSONEncoder().encode(folder))
        #expect(decoded == folder)
    }

    @Test func anOlderFolderWithOnlyAppsStillDecodes() throws {
        let a = app("A")
        let json = """
        {"id": "\(UUID().uuidString)", "name": "Old", "apps": [{"id": "\(a.id.uuidString)", "path": "\(a.path)", "bundleID": "com.a"}]}
        """
        let folder = try JSONDecoder().decode(Folder.self, from: Data(json.utf8))
        #expect(folder.name == "Old")
        #expect(folder.items.map(\.id) == [a.id])
        #expect(folder.apps.map(\.path) == [a.path])
    }

    @Test func itemsWinOverAppsAndOneBadMemberIsSkipped() throws {
        let a = app("A")
        let json = """
        {"name": "F", "apps": [], "items": [
          {"type": "app", "app": {"path": "\(a.path)"}},
          {"type": "folder", "folder": {"name": "Nested", "items": []}},
          {"type": "action", "action": {"name": "Link", "kind": {"type": "openURL", "template": "https://x"}}},
          {"type": "app", "app": {"name": "no path"}}
        ]}
        """
        let folder = try JSONDecoder().decode(Folder.self, from: Data(json.utf8))
        #expect(folder.items.map(\.title) == ["A", "Link"])
    }

    @Test func aGridWithAMixedFolderRoundTripsAtVersionTwo() throws {
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.folder(Folder(name: "F", items: [.action(act), .app(app("A"))]))])])
        g.hasCreatedLayout = true
        let data = try GridStore.encode(g)
        let decoded = try GridStore.decode(data)
        #expect(decoded == g)
        #expect(decoded.version == 2)
    }
}
