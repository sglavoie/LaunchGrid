#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

extension DebugScript {
    static func actionsStep(_ parts: [String], _ arg: String, dir: String, state: AppState, overlay: OverlayController,
        delegate: AppDelegate, strict: Bool) async -> StepResult {
        switch parts[0] {
        case "pickfolder":
            // Settings › Library's Add Folder…: the open panel, then the folder picked kept with its bookmark.
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            if panel.runModal() == .OK, let url = panel.url, !state.prefs.extraFolders.contains(url.path) {
                if PickedFileAccess.addFolder(url, prefs: state.prefs) {
                    delegate.libraryActions.foldersChanged()
                }
            }
            print("folders: \(state.prefs.extraFolders)")
            fflush(stdout)
        case "folders":
            print("folders: \(state.prefs.extraFolders)")
            fflush(stdout)
        case "addaction":
            // "addaction:<json>": an action in the layout's JSON form, on the first free slot
            // (or kept off the pages when "showsOnGrid" is false), as one undoable change.
            guard let action = try? JSONDecoder().decode(Action.self, from: Data(arg.utf8)) else {
                let message = "addaction: not an action: \(arg)"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            state.apply { g in
                if action.showsOnGrid { g.appendToFirstFree([.action(action)]) } else { g.hiddenActions.append(action) }
            }
            print("addaction: \(action.name)")
            fflush(stdout)
        case "runaction":
            // "runaction:<name>[,argument]": runs the action named, as Return on its search result.
            let n = arg.split(separator: ",", maxSplits: 1).map(String.init)
            guard let name = n.first, let action = state.grid.allActions.first(where: { $0.name == name }) else {
                let message = "runaction: no action named \(arg)"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            state.run(action, argument: n.count > 1 ? n[1] : nil)
        case "review":
            // "review:keep|remove|cancel" answers the grid file review sheet (printing its
            // list as "review: [...]"); "review:ask" shows it again.
            reviewAnswer = switch arg {
            case "keep": .alertFirstButtonReturn
            case "remove": .alertSecondButtonReturn
            case "cancel": .alertThirdButtonReturn
            default: nil
            }
        case "replacelayout":
            // "replacelayout:yes|no" answers "Replace your layout with …?"; "replacelayout:ask" asks.
            replaceAnswer = arg == "ask" ? nil : arg == "yes"
        case "exportcommands":
            // "exportcommands:on|off" presets the save panel's checkbox; "exportcommands:ask" doesn't.
            includeCommandsAnswer = arg == "ask" ? nil : arg == "on"
        case "runagain":
            // "runagain:yes|no" answers "run another copy?" without asking; "runagain:ask" asks again.
            runAgainAnswer = arg == "ask" ? nil : arg == "yes"
        case "discardeditor":
            // "discardeditor:yes|no" answers "discard the open editor's changes?"; "discardeditor:ask" asks.
            discardEditorAnswer = arg == "ask" ? nil : arg == "yes"
        case "stopaction", "lastoutput":
            // "stopaction:<name>" and "lastoutput:<name>": the tile menu's Stop and Show Last Output….
            guard let action = state.grid.allActions.first(where: { $0.name == arg }) else {
                let message = "\(parts[0]): no action named \(arg)"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            if parts[0] == "stopaction" { state.stopRuns(of: action.id) } else { state.onShowLastOutput(action) }
        case "runstatus":
            // Each action that ran or runs: "running" (copies), or how its last run ended and its output.
            for action in state.grid.allActions {
                if let handle = state.runningActions[action.id] {
                    print("runstatus: \(action.name) running \(handle.runs.count)")
                } else if let last = state.lastRun[action.id] {
                    print("runstatus: \(action.name) \(DebugUITest.describe(last.ending)) out=\(last.output.debugDescription) err=\(last.errorOutput.debugDescription)")
                }
                if let reason = state.unavailableReason(action) { print("runstatus: \(action.name) unavailable: \(reason)") }
            }
            fflush(stdout)
        case "scripts":
            // Looks at the Application Scripts folder as the grid does when shown, and prints it.
            await state.refreshScripts()
            print("scripts: \(state.actionRunner.scriptsDirectory.path) \(state.scriptNames.map { $0.sorted() } ?? [])")
            fflush(stdout)
        case "openscripts":
            // The editor's Open Scripts Folder.
            state.actionEditor?.openScriptsFolder()
        case "terminalapp":
            // "terminalapp:<path>" (or empty for Terminal), as Settings › General's picker.
            state.prefs.terminalAppPath = arg.isEmpty ? nil : arg
        case "actions":
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            for action in state.grid.allActions {
                print("actions: \(String(decoding: (try? encoder.encode(action)) ?? Data(), as: UTF8.self))")
            }
            fflush(stdout)
        case "pickactionfile", "pickactionapp":
            // "pickactionfile:<name>": the open panel, then the file picked set as what the
            // action named opens, with its sandbox bookmark (the action editor's job, to come);
            // "pickactionapp:<name>" sets the app it opens it with.
            guard let action = state.grid.allActions.first(where: { $0.name == arg }),
                  case .openFile(let path, let appPath) = action.kind else {
                let message = "\(parts[0]): no file action named \(arg)"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = parts[0] == "pickactionfile"
            if parts[0] == "pickactionapp" { panel.allowedContentTypes = [.application] }
            if panel.runModal() == .OK, let url = panel.url, FileAccess.rememberForAction(url) {
                var changed = action
                changed.kind = parts[0] == "pickactionfile" ? .openFile(path: url.path, appPath: appPath)
                    : .openFile(path: path, appPath: url.path)
                state.apply { $0.updateAction(changed) }
            }
            print("\(parts[0]): \(String(describing: state.grid.item(action.id)?.action?.kind))")
            fflush(stdout)
        case "editorpick":
            // "editorpick": the open editor's Choose… for the file to open (an open panel).
            state.actionEditor?.chooseFile()
            print("editorpick: \(state.actionEditor?.filePath ?? "-")")
            fflush(stdout)
        case "neweditor":
            // "neweditor[:page]": the action editor on a new action for that page (the
            // current one by default), as New Action… in the page menu.
            state.newAction(onPage: Int(arg).flatMap { state.grid.pages[safe: $0]?.id })
        case "editaction":
            // "editaction:<name>": the editor on the action named, as Edit Action….
            guard let action = state.grid.allActions.first(where: { $0.name == arg }) else {
                let message = "editaction: no action named \(arg)"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            state.editAction(action.id)
        case "editorfill", "editorsave", "editorcancel", "editortest", "editor":
            // "editorfill:<field>=<value>" sets a field of the open editor (see
            // ActionEditorModel.fill); "editorsave" presses Add/Save, "editorcancel" Cancel,
            // "editortest" Test; "editor" prints its state.
            guard let model = state.actionEditor else {
                let message = "\(parts[0]): no action editor is open"
                print(message); fflush(stdout)
                if strict { return .abort(message) }
                break
            }
            var failure: String?
            switch parts[0] {
            case "editorfill":
                let kv = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                if kv.count != 2 || !model.fill(kv[0], kv[1]) { failure = "editorfill: can't set \(arg)" }
            case "editorsave":
                if model.save(to: state) { delegate.closeActionEditor() }
                else { failure = "editorsave: \(model.errors.joined(separator: " "))" }
            case "editorcancel": delegate.closeActionEditor()
            case "editortest":
                await model.test(with: state)
                print("editortest: \(model.testResult ?? "-")")
            default:
                print("editor: new=\(model.isNew) name=\(model.name) changed=\(model.hasChanges) kind=\(model.kind.rawValue) errors=\(model.errors) warnings=\(model.warnings)")
            }
            fflush(stdout)
            if let failure {
                print(failure); fflush(stdout)
                if strict { return .abort(failure) }
            }
        case "extrafolder":
            // Adds a scan folder without the open panel, as Settings › Library does.
            state.prefs.extraFolders.append(arg)
            delegate.libraryActions.foldersChanged()
        case "mode":
            // "mode:window" (or fullScreen, behindDock), as Settings changes it.
            if let mode = WindowMode(rawValue: arg) {
                state.prefs.windowMode = mode
                overlay.modeChanged()
            }
        case "nudgeplace":
            // Window mode: a move AppKit makes itself (keeping the window on a smaller
            // screen), then the screen change that places the panel, before the move's save.
            guard let window = overlay.window else { break }
            window.setFrameOrigin(NSPoint(x: window.frame.minX + 1, y: window.frame.minY))
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            try? await Task.sleep(for: .milliseconds(600))
            print("nudgeplace: window=\(window.frame.size) saved=\(state.prefs.windowFrames)")
            fflush(stdout)
        case "screenchange":
            // As if a display was added, removed or changed resolution.
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        default: return .unhandled
        }
        return .done
    }
}
#endif
