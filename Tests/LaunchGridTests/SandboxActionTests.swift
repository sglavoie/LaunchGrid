import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// In the serialized sandbox suite: `FileAccess` is shared, and another suite's sandbox would
/// swap its backend while a test here awaits.
extension SandboxFileAccessTests {
    @Test func filesPickedForActionsAreForgottenOnceNoActionUsesThem() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        prefs.customImagePath = "/Users/x/bg.jpg"
        for path in ["/Users/x/notes.txt", "/Users/x/old.txt", "/Users/x/Editor.app", "/Users/x/bg.jpg"] {
            #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path)))
        }
        FileAccess.remember(URL(fileURLWithPath: "/Users/x/Tools"))
        FileAccess.forgetUnused(notIn: ["/Users/x/notes.txt", "/Users/x/Editor.app"], prefs: prefs)
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Editor.app", "/Users/x/Tools", "/Users/x/bg.jpg", "/Users/x/notes.txt"],
                "a folder setting's and the background picture's bookmarks stay")
        #expect(sandbox.closed == ["/Users/x/old.txt"])
        #expect(FileAccess.url(for: "/Users/x/notes.txt") == URL(fileURLWithPath: "/Users/x/notes.txt"))

        prefs.customImagePath = nil
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved.keys.sorted() == ["/Users/x/Tools", "/Users/x/bg.jpg"],
                "the picture had stopped being an action's: its setting forgets it")
    }

    /// The grid can save while the action editor is open (a rescan, a rename): what it picked
    /// but hasn't saved yet keeps its bookmark until the editor closes.
    @Test func filesPickedInAnOpenEditorKeepTheirBookmarksUntilItCloses() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let file = "/Users/x/notes.txt", app = "/Users/x/Editor.app", picture = "/Users/x/icon.png"
        let state = makeState(["A"])
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        state.actionEditor = model
        for path in [file, app, picture] { #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path))) }
        model.filePath = file
        model.appPath = app
        model.imagePath = picture

        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        for path in [file, app, picture] {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still the editor's")
        }

        // Closed without saving, they go at the next save.
        state.actionEditor = nil
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect([file, app, picture].allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
    }

    @Test func changingSettingsKeepsBookmarksUsedByActions() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let folder = "/Users/x/Tools", picture = "/Users/x/bg.jpg", icon = "/Users/x/icon.png"
        let other = "/Users/x/Unused", newPicture = "/Users/x/new.jpg"
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: folder), prefs: prefs))
        #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: other), prefs: prefs))
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: icon), prefs: prefs))
        // Picked for actions too: a folder to open, the picture to open and an action's icon.
        for path in [folder, picture, icon] { #expect(FileAccess.rememberForAction(URL(fileURLWithPath: path))) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))
        #expect(FileAccess.isGranted(icon) && sandbox.saved[icon] != nil, "the old background is still an action's icon")

        let state = makeState(["A"])
        let openFolder = Action(name: "Tools", kind: .openFile(path: folder, appPath: nil))
        let openPicture = Action(name: "Picture", icon: .image(path: icon), kind: .openFile(path: picture, appPath: nil))
        state.apply { $0.pages[0].items += [.action(openFolder), .action(openPicture)] }
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)

        // The settings change; the actions still need the same items.
        prefs.extraFolders.removeAll { $0 == folder || $0 == other }
        FileAccess.releaseSetting(folder, prefs: prefs)
        FileAccess.releaseSetting(other, prefs: prefs)
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        for path in [folder, picture, icon] {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still an action's")
            #expect(!sandbox.closed.contains(path))
        }
        #expect(sandbox.saved[other] == nil && sandbox.closed == [other], "no action used it")
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { sandbox.saved[$0] != nil })

        // They come back at the next launch.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect([folder, picture, icon].allSatisfy(FileAccess.isGranted))

        // Removed, the actions can still come back with ⌘Z: the history keeps their access.
        state.remove([openFolder.id, openPicture.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })

        // Once nothing refers to them, they go as usual.
        FileAccess.forgetUnused(notIn: state.appPathsInUse, prefs: prefs)
        #expect([folder, picture, icon].allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
        #expect(sandbox.saved[newPicture] != nil && FileAccess.isGranted(newPicture), "the background keeps its own")
    }

    @Test func changingSettingsKeepsBookmarksUsedByLoadedActions() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let folder = "/Users/x/Tools", app = "/Users/x/Apps/Viewer.app", other = "/Users/x/Unused"
        let picture = "/Users/x/bg.jpg", newPicture = "/Users/x/new.jpg", notes = "/Users/x/notes.txt"
        // Access comes only from settings: scan folders and the background picture.
        for path in [folder, app, other] { #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: path), prefs: prefs)) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))

        // A loaded layout's actions refer to them, never picked in the action editor: one opens
        // the folder, one opens a file with the app and shows the picture as its icon.
        let state = makeState(["A"])
        let wire = { FileAccess.pathsInUse = { [weak state] in state?.pathsInUse ?? [] } }
        wire()
        let openFolder = Action(name: "Tools", kind: .openFile(path: folder, appPath: nil))
        let openNotes = Action(name: "Notes", icon: .image(path: picture), kind: .openFile(path: notes, appPath: app))
        state.apply { $0.pages[0].items += [.action(openFolder), .action(openNotes)] }
        #expect(sandbox.saved[notes] == nil, "an imported path gets no bookmark")

        // The settings change before anything was saved.
        prefs.extraFolders.removeAll { [folder, app, other].contains($0) }
        for path in [folder, app, other] { FileAccess.releaseSetting(path, prefs: prefs) }
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        let used = [folder, app, picture]
        for path in used {
            #expect(FileAccess.isGranted(path) && sandbox.saved[path] != nil, "\(path) is still an action's")
            #expect(!sandbox.closed.contains(path))
        }
        #expect(sandbox.saved[other] == nil && sandbox.closed == [other], "no action used it")
        #expect(sandbox.saved[notes] == nil && !FileAccess.isGranted(notes))
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { sandbox.saved[$0] != nil })

        // They come back at the next launch, and stay the actions' until no action uses them.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(used.allSatisfy(FileAccess.isGranted))
        #expect(FileAccess.isGranted(newPicture))
        wire()

        // Removed, undone and redone, the actions can still come back: the history keeps access.
        state.remove([openFolder.id, openNotes.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })
        state.undo()
        #expect(state.grid.allActions.count == 2)
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        state.redo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, prefs: prefs)
        #expect(used.allSatisfy { FileAccess.isGranted($0) && sandbox.saved[$0] != nil })

        // Once neither a setting, an action nor the history refers to them, they go.
        FileAccess.forgetUnused(notIn: state.appPathsInUse, prefs: prefs)
        #expect(used.allSatisfy { !FileAccess.isGranted($0) && sandbox.saved[$0] == nil })
        #expect(used.allSatisfy(sandbox.closed.contains))
        #expect(sandbox.saved[newPicture] != nil && FileAccess.isGranted(newPicture), "the background keeps its own")
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(!used.contains(where: FileAccess.isGranted) && FileAccess.isGranted(newPicture))
    }

    // A folder whose name ends in .app looks like a Browse-added app to save-time cleanup.
    @Test(arguments: ["/Users/x/Tools", "/Users/x/Tools.app"])
    func changingSettingsKeepsFolderBookmarksUsedByLoadedActionDescendants(tools: String) {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let docs = "/Users/x/Docs"
        let notes = "\(tools)/notes.txt", viewer = "\(tools)/Viewer.app", icon = "\(tools)/icon.png"
        // Starts like `docs`, but isn't inside it.
        let sibling = "/Users/x/Docsets/a.txt"
        // Holds the grid's apps, which don't keep it.
        let apps = "/Applications"
        // Access comes only from settings: three scan folders.
        for path in [tools, docs, apps] { #expect(PickedFileAccess.addFolder(URL(fileURLWithPath: path), prefs: prefs)) }

        // A loaded layout's actions use a file, an app and a picture inside `tools`, and a file
        // next to `docs`, none of them picked in the action editor.
        let state = makeState(["A"])
        let wire = {
            FileAccess.pathsInUse = { [weak state] in state?.pathsInUse ?? [] }
            FileAccess.actionPathsInUse = { [weak state] in state?.actionPathsInUse ?? [] }
        }
        wire()
        let openNotes = Action(name: "Notes", icon: .image(path: icon), kind: .openFile(path: notes, appPath: viewer))
        let openSibling = Action(name: "Docset", kind: .openFile(path: sibling, appPath: nil))
        state.apply { $0.pages[0].items += [.action(openNotes), .action(openSibling)] }

        // The settings change: `tools` stays for the actions inside it, `docs` goes.
        #expect(state.appPathsInUse.contains { $0.hasPrefix(apps + "/") })
        prefs.extraFolders.removeAll { [tools, docs, apps].contains($0) }
        for path in [tools, docs, apps] { FileAccess.releaseSetting(path, prefs: prefs) }
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil, "the actions inside it still need it")
        #expect(!sandbox.closed.contains(tools))
        #expect(sandbox.saved[docs] == nil && sandbox.closed.contains(docs), "a similarly named sibling doesn't keep it")
        #expect(sandbox.saved[apps] == nil && sandbox.closed.contains(apps), "the grid's apps inside it don't keep it")
        #expect(sandbox.closed.count == 2)
        for path in [notes, viewer, icon, sibling] {
            #expect(sandbox.saved[path] == nil && !FileAccess.isGranted(path), "\(path) gets no access of its own")
        }
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // It comes back at the next launch.
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(FileAccess.isGranted(tools))
        wire()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // Removed, undone and redone, the action can still come back: the history keeps access.
        state.remove([openNotes.id])
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)
        state.undo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        state.redo()
        FileAccess.forgetUnused(notIn: state.pathsInUse, actionsInUse: state.actionPathsInUse, prefs: prefs)
        #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil)

        // Each of them alone keeps it: the file, the app that opens it, the picture.
        for path in [notes, viewer, icon] {
            FileAccess.forgetUnused(notIn: state.appPathsInUse.union([path]), actionsInUse: [path], prefs: prefs)
            #expect(FileAccess.isGranted(tools) && sandbox.saved[tools] != nil, "\(path) still needs it")
        }

        // Once nothing inside it is referred to, even in the history, it goes.
        FileAccess.forgetUnused(notIn: state.appPathsInUse.union([sibling]), actionsInUse: [sibling], prefs: prefs)
        #expect(!FileAccess.isGranted(tools) && sandbox.saved[tools] == nil && sandbox.closed.contains(tools))
        FileAccess.reset()
        sandbox.install()
        FileAccess.restore(prefs: prefs)
        #expect(!FileAccess.isGranted(tools))
    }

    @Test func aFolderBookmarkCoversOnlyWhatIsInsideIt() {
        #expect(FileAccess.isUsed("/Users/x/Tools", exactly: ["/Users/x/Tools"], inside: []))
        #expect(FileAccess.isUsed("/Users/x/Tools", exactly: [], inside: ["/Users/x/Tools/a/b.txt"]))
        #expect(!FileAccess.isUsed("/Users/x/Tools", exactly: ["/Users/x/Tools/a/b.txt"], inside: []), "only actions keep a folder")
        #expect(!FileAccess.isUsed("/Users/x/Tools", exactly: [], inside: ["/Users/x/ToolsOld/a.txt", "/Users/x"]))
    }

    @Test func aSettingSharedWithALoadedActionOutlivesItAfterASave() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let picture = "/Users/x/bg.jpg", newPicture = "/Users/x/new.jpg"
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: picture), prefs: prefs))
        // A save reported the picture as an action's icon; the grid is not asked again.
        FileAccess.forgetUnused(notIn: [picture], prefs: prefs)
        #expect(PickedFileAccess.replaceImage(with: URL(fileURLWithPath: newPicture), prefs: prefs))
        #expect(FileAccess.isGranted(picture) && sandbox.saved[picture] != nil)
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved[picture] == nil && sandbox.closed == [picture])
    }

    @Test func aMovedFilesBookmarkStaysAnActionsAtItsNewPlace() {
        sandbox.install()
        defer { FileAccess.reset() }
        let prefs = testPreferences()
        let old = "/Users/x/notes.txt", new = "/Users/x/Archive/notes.txt"
        FileAccess.rememberForAction(URL(fileURLWithPath: old))
        FileAccess.reset()
        sandbox.install()
        sandbox.moves[old] = new
        #expect(FileAccess.restore(prefs: prefs) == [old: new])
        FileAccess.forgetUnused(notIn: [], prefs: prefs)
        #expect(sandbox.saved.isEmpty, "still counted as an action's file, so it goes when unused")
    }

    @Test func actionFilesAndTheirAppsAreInUseThroughTheHistory() {
        let state = makeState(["A"])
        let file = Action(name: "Notes", kind: .openFile(path: "/Users/x/notes.txt", appPath: "/Users/x/Editor.app"))
        state.apply { $0.pages[0].items.append(.action(file)) }
        state.remove([file.id])
        #expect(state.pathsInUse.isSuperset(of: ["/Users/x/notes.txt", "/Users/x/Editor.app", "/Applications/A.app"]),
                "⌘Z can bring it back")
        #expect(!state.appPathsInUse.contains("/Users/x/notes.txt"))
    }

    @Test func aPendingBookmarkIsRetriedWhenTheActionRuns() async throws {
        sandbox.install()
        defer { FileAccess.reset() }
        let old = "/Volumes/Ext/notes.txt", new = "/Volumes/Ext/Moved/notes.txt"
        FileAccess.rememberForAction(URL(fileURLWithPath: old))
        FileAccess.reset()
        sandbox.install()
        #expect(FileAccess.hasPendingBookmark(old))
        sandbox.moves[old] = new
        let state = makeState(["A"])
        let opener = FakeOpener()
        opener.install(on: state)
        let file = Action(name: "Notes", kind: .openFile(path: old, appPath: nil))
        state.apply { $0.pages[0].items.append(.action(file)) }
        await state.run(file, argument: nil)?.value
        #expect(opener.opened.map(\.path) == [new], "followed to where it went")
        #expect(state.grid.item(file.id)?.action?.kind == .openFile(path: new, appPath: nil))
        #expect(!FileAccess.hasPendingBookmark(new))
    }
}

@MainActor @Suite(.tempDir) struct ActionEditorTests {
    let gh = Action(name: "Search GitHub", keywords: ["gh"], kind: .openURL(template: "https://github.com/search?q={query}"))

    @Test func theEditorKnowsWhenItHasChangesAndWhichActionItIsFor() {
        let fresh = ActionEditorModel(action: nil, pageID: nil, others: [gh])
        #expect(!fresh.hasChanges && fresh.edits(nil) && !fresh.edits(gh))
        fresh.template = "https://example.com"
        #expect(fresh.hasChanges)
        fresh.template = ""
        #expect(!fresh.hasChanges, "back as it was is no change")

        let existing = ActionEditorModel(action: gh, pageID: nil, others: [gh])
        #expect(!existing.hasChanges, "filling in the action's own fields is no change")
        #expect(existing.edits(gh) && !existing.edits(nil))
        existing.symbol = "bolt"
        existing.iconChoice = .symbol
        #expect(existing.hasChanges)
    }

    @Test func aNewLinkActionGoesToTheChosenPageAsOneUndoStep() throws {
        let state = makeState(["A", "B"])
        state.apply { $0.pages.append(Page(items: [.app(AppRef(bundleID: "c", path: "/Applications/C.app", name: "C"))])) }
        let model = ActionEditorModel(action: nil, pageID: state.grid.pages[1].id, others: state.grid.allActions)
        #expect(!model.save(to: state), "nothing saves without a name and a link")
        #expect(model.errors.count == 2)
        model.name = "Docs"
        model.template = "https://example.com/{query}"
        model.keywordsText = "Docs, d"
        #expect(model.errors.isEmpty && model.save(to: state))
        let saved = try #require(state.grid.pages[1].items.last?.action)
        #expect(saved.name == "Docs" && saved.keywords == ["docs", "d"] && saved.icon == .symbol("link"))
        state.undo()
        #expect(state.grid.allActions.isEmpty)
    }

    @Test func validationNeedsANameAValidLinkAndKeywordsWithoutSpaces() {
        let model = ActionEditorModel(action: nil, pageID: nil, others: [gh])
        model.name = "  "
        model.template = "not a link"
        model.keywordsText = "ok, two words"
        #expect(model.errors == ["Enter a name.", "This isn't a valid link. Include its scheme, as in https://",
                                 "Keywords can't contain spaces: “two words”"])
        model.name = "Docs"
        model.template = "https://example.com/?q={query}"
        model.keywordsText = "GH"
        #expect(model.errors.isEmpty)
        #expect(model.warnings == ["“gh” is also a keyword of Search GitHub."], "a repeated keyword warns, not blocks")
        #expect(model.canSave)
        // As search tells keywords apart: case and accents in either action don't hide a repeat.
        let cafe = Action(name: "Café", keywords: ["CAFÉ"], kind: .openURL(template: "https://example.com"))
        let other = ActionEditorModel(action: nil, pageID: nil, others: [cafe])
        other.keywordsText = "cafe, Cafe, café"
        #expect(other.keywords == ["cafe"])
        #expect(other.warnings == ["“cafe” is also a keyword of Café."])
        model.kind = .command
        #expect(model.errors == [Sandbox.isActive || !ActionEditorModel.KindChoice.command.isAvailable
                                 ? ActionRunner.Failure.commandsUnavailable.message : "Enter a command."] && !model.canSave)
        model.kind = .file
        #expect(model.errors == ["Choose a file or folder."])
        model.kind = .shortcut
        #expect(model.errors == ["Enter the name of a Shortcut."])
        model.shortcutName = "Make GIF"
        #expect(model.draft?.kind == .shortcut(name: "Make GIF", input: nil))
    }

    @Test func editingKeepsItsPlaceAndIDAndIsOneUndoStep() throws {
        let state = makeState(["A"])
        state.apply { $0.pages[0].items.append(.action(gh)) }
        let model = ActionEditorModel(action: gh, pageID: nil, others: state.grid.allActions)
        #expect(model.warnings.isEmpty, "its own keywords aren't repeats")
        #expect(model.iconChoice == .automatic && model.kind == .link && model.keywordsText == "gh")
        model.keywordsText = "ghs"
        model.fill("emoji", "🐙")
        #expect(model.save(to: state))
        #expect(state.grid.pages[0].items[1] == .action(Action(id: gh.id, name: gh.name, keywords: ["ghs"], icon: .emoji("🐙"), kind: gh.kind)))
        state.undo()
        #expect(state.grid.pages[0].items[1] == .action(gh))
    }

    @Test func searchOnlyMovesOffThePageAndBackAndAnEditedCommandKeepsItsKind() throws {
        let state = makeState(["A"])
        let shell = Action(name: "Build", kind: .shell(command: "make", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        state.apply { $0.pages[0].items += [.action(gh), .action(shell)] }
        state.setShowsOnGrid(gh.id, false)
        #expect(state.grid.pages[0].items.map(\.title) == ["A", "Build"] && state.grid.hiddenActions.map(\.name) == ["Search GitHub"])
        state.undo()
        #expect(state.grid.hiddenActions.isEmpty && state.grid.pages[0].items.count == 3)
        let model = ActionEditorModel(action: shell, pageID: nil, others: [])
        model.name = "Build All"
        #expect(model.errors.isEmpty && model.save(to: state))
        #expect(state.grid.item(shell.id)?.action?.kind == shell.kind)
    }

    @Test func testRunsTheUnsavedDraftWithItsArgument() async throws {
        let state = makeState(["A"])
        let opener = FakeOpener()
        opener.install(on: state)
        let model = ActionEditorModel(action: nil, pageID: nil, others: [])
        model.template = "https://example.com/?q={query}"
        model.testArgument = "a b"
        await model.test(with: state)
        #expect(opener.opened == [URL(string: "https://example.com/?q=a%20b")!])
        #expect(model.testFailed == false && state.grid.allActions.isEmpty)
    }
}

@MainActor @Suite(.tempDir) struct ActionReviewRunTests {
    let link = Action(name: "Docs", kind: .openURL(template: "https://example.com/docs"), needsReview: true)

    @Test func anActionNeedingReviewOpensTheEditorInsteadOfRunning() async throws {
        let opener = FakeOpener()
        let state = makeState(["A"])
        opener.install(on: state)
        state.apply { $0.pages[0].items.append(.action(link)) }
        state.isShown = true
        var edited: [Action?] = []
        state.onEditAction = { action, _ in edited.append(action) }
        var hid = 0
        state.onHideForLaunch = { hid += 1 }

        #expect(state.run(link, argument: nil) == nil)
        state.activate(.action(link))
        #expect(edited.map { $0?.id } == [link.id, link.id] && hid == 0 && opener.opened.isEmpty)

        // Saving it from the editor clears the flag, and then it runs.
        let model = ActionEditorModel(action: try #require(edited.first ?? nil), pageID: nil, others: state.grid.allActions)
        #expect(model.needsReview)
        #expect(model.save(to: state))
        let saved = try #require(state.grid.item(link.id)?.action)
        #expect(!saved.needsReview && saved.kind == link.kind && saved.name == link.name)
        await state.run(saved, argument: nil)?.value
        #expect(opener.opened == [URL(string: "https://example.com/docs")!] && edited.count == 2)
        state.undo()
        #expect(state.grid.item(link.id)?.action?.needsReview == true, "undo brings the review back")
    }

    @Test func aCommandNeedingReviewDoesNotStart() throws {
        let state = makeState(["A"])
        let command = Action(name: "Touch", kind: .shell(command: "touch \(TempDir.url.path)/ran", runMode: .background,
                                                          workingDirectory: nil, timeoutSeconds: nil), needsReview: true)
        state.apply { $0.pages[0].items.append(.action(command)) }
        var edited = 0
        state.onEditAction = { _, _ in edited += 1 }
        #expect(state.run(command, argument: nil) == nil)
        #expect(edited == 1 && state.runningActions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: TempDir.url.appendingPathComponent("ran").path))
    }

    @Test func theAppsOwnLayoutLoadsWithoutReview() throws {
        let dir = TempDir.url
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = GridStore(url: dir.appendingPathComponent("grid.json"))
        let command = Action(name: "Build", kind: .shell(command: "make", runMode: .background, workingDirectory: nil, timeoutSeconds: nil))
        try store.save(Grid(rows: 3, columns: 4, pages: [Page(items: [.action(command)])],
                            hiddenActions: [Action(name: "Deep", kind: .openURL(template: "obsidian://x"), showsOnGrid: false)]))
        let state = AppState(prefs: testPreferences(), store: store)
        #expect(state.grid.allActions.count == 2 && state.grid.allActions.allSatisfy { !$0.needsReview })
    }
}
