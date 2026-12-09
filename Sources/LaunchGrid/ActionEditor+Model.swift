import AppKit
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

/// What the action editor holds while it's open: the fields of one action, new or existing,
/// unsaved until `save`. Kept apart from the view so the debug scripts and tests can fill it.
@MainActor @Observable
final class ActionEditorModel {
    enum KindChoice: String, CaseIterable, Identifiable {
        case link, file, shortcut, command, script
        var id: Self { self }

        var title: String {
            switch self {
            case .link: String(localized: "Link")
            case .file: String(localized: "File")
            case .shortcut: String(localized: "Shortcut")
            case .command: String(localized: "Command")
            case .script: String(localized: "Script")
            }
        }

        /// A sandboxed build can't run commands; one already in the layout keeps its own.
        var isAvailable: Bool { self != .command || ActionRunner.commandsAvailable }

        init(_ kind: ActionKind) {
            self = switch kind {
            case .openURL: .link
            case .openFile: .file
            case .shortcut: .shortcut
            case .shell: .command
            case .userScript: .script
            }
        }
    }

    enum IconChoice: String, CaseIterable, Identifiable {
        case automatic, symbol, emoji, image
        var id: Self { self }

        var title: String {
            switch self {
            case .automatic: String(localized: "Automatic")
            case .symbol: String(localized: "Symbol")
            case .emoji: String(localized: "Emoji")
            case .image: String(localized: "Image")
            }
        }
    }

    /// The symbols offered for an icon.
    static let symbols = [
        "star", "heart", "bolt", "flame", "sparkles", "lightbulb", "globe", "link",
        "magnifyingglass", "safari", "doc", "doc.text", "folder", "book", "bookmark", "tray",
        "envelope", "paperplane", "bubble.left", "phone", "calendar", "clock", "timer", "music.note",
        "play.circle", "camera", "photo", "film", "mic", "terminal",
        "chevron.left.forwardslash.chevron.right", "hammer", "gearshape", "cpu", "network", "cloud",
        "house", "cart", "map", "square.stack.3d.up",
    ]

    /// The action being edited; nil for a new one.
    let original: Action?
    /// The page a new action goes to.
    let pageID: UUID?
    /// The ID the saved action gets: the original's, or a new one kept across Test and Save.
    let id: UUID
    var name = ""
    /// Comma-separated, as typed.
    var keywordsText = ""
    var kind: KindChoice = .link
    var template = ""
    var filePath = ""
    /// The app to open the file with; nil for its default app.
    var appPath: String?
    var shortcutName = ""
    var shortcutInput = ""
    var command = ""
    var runMode: RunMode = .background
    /// Empty for the home folder.
    var workingDirectory = ""
    var timeout = CodeJob.defaultTimeout
    var scriptName = ""
    /// One argument per line, as typed.
    var argumentsText = ""
    /// The scripts in the Application Scripts folder, for the picker.
    var scripts: [String] = []
    /// Where the scripts are; tests point it elsewhere.
    var scriptsDirectory = ActionRunner.applicationScriptsDirectory
    var iconChoice: IconChoice = .automatic
    var symbol = "star"
    var emoji = "" { didSet { if emoji.count > 1 { emoji = String(emoji.suffix(1)) } } }
    var imagePath: String?
    var showsOnGrid = true
    /// What Test hands the action as the text typed after its keyword.
    var testArgument = ""
    /// What the last Test did, to show and read out.
    var testResult: String?
    var testFailed = false
    /// The person's Shortcuts, for the picker (the downloadable build only).
    var shortcuts: [String] = []

    /// Every other action's keywords, to warn about one used twice.
    private let otherKeywords: [String: String]

    init(action: Action?, pageID: UUID?, others: [Action]) {
        original = action
        self.pageID = pageID
        id = action?.id ?? UUID()
        var keywords: [String: String] = [:]
        for other in others where other.id != action?.id {
            // As search compares them: `Cafe` and `café` are the same keyword.
            for k in other.keywords where keywords[Search.normalize(k)] == nil { keywords[Search.normalize(k)] = other.name }
        }
        otherKeywords = keywords
        // Whichever way init ends, what it filled in is the baseline for `hasChanges`.
        defer { initialFields = fields }
        guard let action else { return }
        name = action.name
        keywordsText = action.keywords.joined(separator: ", ")
        kind = KindChoice(action.kind)
        showsOnGrid = action.showsOnGrid
        switch action.kind {
        case .openURL(let t): template = t
        case .openFile(let path, let app): (filePath, appPath) = (path, app)
        case .shortcut(let n, let input): (shortcutName, shortcutInput) = (n, input ?? "")
        case .shell(let c, let mode, let directory, let seconds):
            (command, runMode, workingDirectory) = (c, mode, directory ?? "")
            timeout = CodeJob.timeout(seconds)
        case .userScript(let file, let arguments, let mode):
            (scriptName, runMode) = (file, mode)
            argumentsText = arguments.joined(separator: "\n")
            loadedArguments = (arguments, argumentsText)
        }
        switch action.icon {
        case action.kind.defaultIcon: iconChoice = .automatic
        case .symbol(let s): (iconChoice, symbol) = (.symbol, s)
        case .emoji(let e): (iconChoice, emoji) = (.emoji, e)
        case .image(let path): (iconChoice, imagePath) = (.image, path)
        }
    }

    var isNew: Bool { original == nil }

    /// Whether this editor is for `action`, or for a new action when that's nil.
    func edits(_ action: Action?) -> Bool { original?.id == action?.id }

    /// The fields as first filled in, for `hasChanges`.
    @ObservationIgnored private var initialFields: [String] = []
    /// The script's arguments as loaded, and the text shown for them. One line per argument
    /// can't show an empty one or one with a line break; they're kept unless the text changes.
    @ObservationIgnored private var loadedArguments: (list: [String], text: String)?

    /// Everything the person can change, as text, to compare.
    private var fields: [String] {
        [name, keywordsText, kind.rawValue, template, filePath, appPath ?? "", shortcutName, shortcutInput,
         command, runMode.rawValue, workingDirectory, String(timeout), scriptName, argumentsText,
         iconChoice.rawValue, symbol, emoji, imagePath ?? "", String(showsOnGrid), testArgument]
    }

    /// Whether anything was changed since the editor opened: closing it would lose that.
    var hasChanges: Bool { fields != initialFields }

    /// It came from a grid file and hasn't run yet: the editor says to check it, and saving it
    /// (which the draft does, without the flag) lets it run.
    var needsReview: Bool { original?.needsReview ?? false }

    /// The keywords as saved: split at commas, trimmed and lowercased, without blanks, each once
    /// as search tells them apart.
    var keywords: [String] {
        var seen = Set<String>()
        return keywordsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty && seen.insert(Search.normalize($0)).inserted }
    }

    /// The script's arguments: one per line (any line break, CRLF too), blank lines left out;
    /// as loaded while their text is unchanged.
    var arguments: [String] {
        if let loadedArguments, argumentsText == loadedArguments.text { return loadedArguments.list }
        return argumentsText.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// The kind as filled in; nil for a command in the sandboxed build, unless the action
    /// already was one (it keeps it).
    var actionKind: ActionKind? {
        switch kind {
        case .link: return .openURL(template: template.trimmingCharacters(in: .whitespacesAndNewlines))
        case .file: return .openFile(path: filePath, appPath: appPath)
        case .shortcut: return .shortcut(name: shortcutName.trimmingCharacters(in: .whitespaces),
                                         input: shortcutInput.isEmpty ? nil : shortcutInput)
        case .command:
            guard kind.isAvailable else { return original.map(\.kind).flatMap { KindChoice($0) == kind ? $0 : nil } }
            return .shell(command: command, runMode: runMode,
                          workingDirectory: workingDirectory.isEmpty ? nil : workingDirectory,
                          timeoutSeconds: timeout == CodeJob.defaultTimeout ? nil : CodeJob.timeout(timeout))
        case .script:
            return .userScript(fileName: scriptName, arguments: arguments, runMode: runMode)
        }
    }

    /// Whether the run mode can be In Terminal: the sandboxed build can't open a terminal.
    var terminalAvailable: Bool { !Sandbox.isActive }

    var icon: ActionIcon? {
        switch iconChoice {
        case .automatic: nil
        case .symbol: .symbol(symbol)
        case .emoji: emoji.isEmpty ? nil : .emoji(emoji)
        case .image: imagePath.map { .image(path: $0) }
        }
    }

    /// The action as the editor has it.
    var draft: Action? {
        guard let actionKind else { return nil }
        return Action(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), keywords: keywords,
                      icon: icon, kind: actionKind, showsOnGrid: showsOnGrid)
    }

    /// What's wrong with the kind's own fields, which also keeps Test from running.
    var kindError: String? {
        switch kind {
        case .link:
            let t = template.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return String(localized: "Enter a link.") }
            let sample = t.replacingOccurrences(of: ActionKind.argumentPlaceholder, with: "test")
            guard let url = URL(string: sample, encodingInvalidCharacters: false), url.scheme?.isEmpty == false else {
                return String(localized: "This isn't a valid link. Include its scheme, as in https://")
            }
            return nil
        case .file:
            return filePath.isEmpty ? String(localized: "Choose a file or folder.") : nil
        case .shortcut:
            return shortcutName.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "Enter the name of a Shortcut.") : nil
        case .command:
            // One already in the layout can still be renamed and given keywords.
            guard kind.isAvailable else { return actionKind == nil ? ActionRunner.Failure.commandsUnavailable.message : nil }
            if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return String(localized: "Enter a command.") }
            do { _ = try ActionRunner.substitutingArgument(in: command) } catch { return error.localizedDescription }
            return nil
        case .script:
            if scriptName.isEmpty { return String(localized: "Choose a script.") }
            if runMode == .terminal && !terminalAvailable { return ActionRunner.Failure.terminalUnavailable.message }
            return nil
        }
    }

    /// What keeps the action from being saved.
    var errors: [String] {
        var errors: [String] = []
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { errors.append(String(localized: "Enter a name.")) }
        if let kindError { errors.append(kindError) }
        let spaced = keywordsText.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.contains(where: \.isWhitespace) }
        if !spaced.isEmpty {
            errors.append(String(localized: "Keywords can't contain spaces: \(spaced.map { "“\($0)”" }.formatted(.list(type: .and)))"))
        }
        return errors
    }

    /// Worth knowing, but no reason not to save: a keyword another action has too. Search lists
    /// both.
    var warnings: [String] {
        var warnings = keywords.compactMap { k in
            otherKeywords[Search.normalize(k)].map { String(localized: "“\(k)” is also a keyword of \($0).") }
        }
        // Invisible or direction-changing characters make what's shown differ from what runs.
        let shown: [String] = switch kind {
        case .command: [command, workingDirectory]
        case .script: [scriptName, argumentsText]
        case .link: [template]
        case .file: [filePath, appPath ?? ""]
        case .shortcut: [shortcutName, shortcutInput]
        }
        let hidden = ActionKind.hiddenCharacters(in: ([name] + shown).joined(separator: "\n"))
        if !hidden.isEmpty {
            warnings.append(String(localized: "This action contains invisible or direction-changing characters (\(hidden.formatted(.list(type: .and)))), which can make it read differently from what it does. Retype it to be sure."))
        }
        // It may be put in the folder later: the tile says so meanwhile.
        if kind == .script, !scriptName.isEmpty, scriptsLoaded, !scripts.contains(scriptName) {
            warnings.append(ActionRunner.Failure.scriptNotFound(scriptName).message)
        }
        return warnings
    }

    /// Whether `scripts` was read yet.
    var scriptsLoaded = false

    /// Reads the Application Scripts folder off the main thread, for the picker.
    func loadScripts() async {
        let dir = scriptsDirectory
        scripts = await Disk.run { ActionRunner.scripts(in: dir) }
        scriptsLoaded = true
    }

    /// Creates the Application Scripts folder when it's missing and shows it in Finder.
    func openScriptsFolder() {
        let dir = scriptsDirectory
        // The sandboxed build may only ask for it to be made, not make it itself.
        _ = try? FileManager.default.url(for: .applicationScriptsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: dir.path) {
            NSWorkspace.shared.open(dir)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([dir.deletingLastPathComponent()])
        }
    }

    func chooseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url { workingDirectory = url.path }
    }

    var canSave: Bool { errors.isEmpty && draft != nil }

    /// Saves as one undo step. Returns false, changing nothing, while something is wrong.
    @discardableResult
    func save(to state: AppState) -> Bool {
        guard canSave, let draft else { return false }
        state.saveAction(draft, pageID: isNew ? pageID : nil)
        return true
    }

    /// Runs the action as filled in, with the test argument when it takes one.
    func test(with state: AppState) async {
        guard kindError == nil, let draft else { return }
        let argument = draft.kind.takesArgument && !testArgument.isEmpty ? testArgument : nil
        testResult = nil
        if let error = await state.test(draft, argument: argument) {
            (testResult, testFailed) = (String(localized: "Could not run it: \(error.localizedDescription)"), true)
        } else {
            (testResult, testFailed) = (String(localized: "Ran \(draft.name.isEmpty ? String(localized: "the action") : draft.name)"), false)
        }
    }

    // MARK: Choosing files

    /// The file, app and picture picked here, saved or not: their bookmarks stay while the
    /// editor is open, even if the grid saves (and lets go of unused ones) in the meantime.
    var pickedPaths: Set<String> {
        Set([filePath.isEmpty ? nil : filePath, appPath, imagePath].compactMap { $0 })
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url, FileAccess.rememberForAction(url) { filePath = url.path }
    }

    func chooseApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url, FileAccess.rememberForAction(url) { appPath = url.path }
    }

    func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = String(localized: "Choose")
        if panel.runModal() == .OK, let url = panel.url, FileAccess.rememberForAction(url) {
            imagePath = url.path
            iconChoice = .image
        }
    }

    /// Reads the person's Shortcuts off the main thread. The sandbox can't run `shortcuts`, so
    /// that build has a plain text field only.
    func loadShortcuts() async {
        #if !APP_STORE
        let names = await Task.detached { Self.listShortcuts() }.value
        shortcuts = names
        #endif
    }

    #if !APP_STORE
    nonisolated static func listShortcuts() -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
        process.arguments = ["list"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return [] }
        // A stalled Shortcuts service would otherwise leave this thread, and `shortcuts`,
        // waiting for good each time an editor opens. Ending it closes the pipe, so the read ends.
        let timeout = DispatchWorkItem { [process] in if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        guard process.terminationStatus == 0, process.terminationReason == .exit else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
            .filter { !$0.isEmpty }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
    #endif

    // MARK: Debug scripts

    /// Sets a field by name, for the debug scripts and UI scenarios: SwiftUI's fields have no
    /// names to reach them by over Accessibility on the test Mac. Returns false for an unknown
    /// field or value.
    @discardableResult
    func fill(_ field: String, _ value: String) -> Bool {
        switch field {
        case "name": name = value
        case "keywords": keywordsText = value
        case "kind": guard let k = KindChoice(rawValue: value) else { return false }; kind = k
        case "template": template = value
        case "file": filePath = value
        case "app": appPath = value.isEmpty ? nil : value
        case "shortcut": shortcutName = value
        case "input": shortcutInput = value
        case "command": command = value
        case "runmode": guard let m = RunMode(rawValue: value) else { return false }; runMode = m
        case "workdir": workingDirectory = value
        case "timeout": guard let t = Int(value) else { return false }; timeout = t
        case "script": scriptName = value
        // "\n" between arguments: a debug script's step can't hold a newline.
        case "arguments": argumentsText = value.replacingOccurrences(of: "\\n", with: "\n")
        case "showongrid": guard let b = Bool(value) else { return false }; showsOnGrid = b
        case "argument": testArgument = value
        case "symbol": (iconChoice, symbol) = (.symbol, value)
        case "emoji": (iconChoice, emoji) = (.emoji, value)
        case "image": (iconChoice, imagePath) = (.image, value)
        case "icon": guard let c = IconChoice(rawValue: value) else { return false }; iconChoice = c
        default: return false
        }
        return true
    }
}
