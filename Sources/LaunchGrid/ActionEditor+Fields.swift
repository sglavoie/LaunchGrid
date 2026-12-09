import AppKit
import SwiftUI
import LaunchGridCore

extension ActionEditor {
    @ViewBuilder var iconFields: some View {
        Picker("Icon", selection: $model.iconChoice) {
            ForEach(ActionEditorModel.IconChoice.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        switch model.iconChoice {
        case .automatic:
            Text("The kind's own symbol.").font(.caption).foregroundStyle(.secondary)
        case .symbol:
            LazyVGrid(columns: Array(repeating: SwiftUI.GridItem(.fixed(34), spacing: 6), count: 10), spacing: 6) {
                ForEach(ActionEditorModel.symbols, id: \.self) { name in
                    let chosen = model.symbol == name
                    Button { model.symbol = name } label: {
                        Image(systemName: name)
                            .font(.system(size: 15))
                            .frame(width: 32, height: 28)
                            .background(chosen ? Color.accentColor.opacity(0.25) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(chosen ? Color.accentColor : .clear))
                    }
                    .buttonStyle(.plain)
                    .help(name)
                    .accessibilityLabel(Text(Self.spoken(name)))
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
        case .emoji:
            TextField("Emoji", text: $model.emoji, prompt: Text("🚀"))
                .accessibilityHint(Text("Type or paste one emoji. Press Control-Command-Space for the emoji picker."))
        case .image:
            HStack {
                Text(model.imagePath.map { FileManager.default.displayName(atPath: $0) } ?? String(localized: "No image chosen"))
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(model.imagePath == nil ? .secondary : .primary)
                Spacer()
                Button("Choose Image…") { model.chooseImage() }
            }
        }
    }

    @ViewBuilder var kindFields: some View {
        switch model.kind {
        case .link:
            TextField("Link", text: $model.template, prompt: Text("https://github.com/search?q={query}"))
            Text("Use {query} for what you type after a keyword.")
                .font(.caption).foregroundStyle(.secondary)
        case .file:
            LabeledContent("File") {
                HStack {
                    // The whole path, with its extension: a Finder name can hide that it's an
                    // app or a script, which matters when checking an action from a grid file.
                    Text(model.filePath.isEmpty ? String(localized: "None") : (model.filePath as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.filePath)
                    Button("Choose…") { model.chooseFile() }
                }
            }
            LabeledContent("Open with") {
                HStack {
                    Text(model.appPath.map { FileManager.default.displayName(atPath: $0) } ?? String(localized: "Default app"))
                        .lineLimit(1)
                        .help(model.appPath ?? "")
                    Button("Choose…") { model.chooseApp() }
                        .accessibilityLabel(Text("Choose app to open with"))
                    if model.appPath != nil {
                        Button("Use Default") { model.appPath = nil }
                    }
                }
            }
        case .shortcut:
            HStack {
                TextField("Shortcut", text: $model.shortcutName, prompt: Text("Name of the Shortcut"))
                #if !APP_STORE
                if !model.shortcuts.isEmpty {
                    Menu {
                        ForEach(model.shortcuts, id: \.self) { name in Button(name) { model.shortcutName = name } }
                    } label: { Text("Choose") }
                    .fixedSize()
                    .accessibilityLabel(Text("Choose a Shortcut"))
                }
                #endif
            }
            TextField("Input", text: $model.shortcutInput, prompt: Text("Optional"))
            Text("Use {query} in the input for what you type after a keyword. With no input, what you type is the input.")
                .font(.caption).foregroundStyle(.secondary)
        case .command:
            if model.kind.isAvailable {
                commandFields
            } else {
                if let kind = model.actionKind {
                    // Made in the downloadable build: shown as it is, kept on saving.
                    Text(Self.describe(kind)).font(.callout.monospaced()).textSelection(.enabled)
                }
                Text("Commands run only in the version of LaunchGrid from its website. Use a script in the Application Scripts folder, or a Shortcut, instead.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        case .script:
            scriptFields
        }
    }

    @ViewBuilder var commandFields: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Command").font(.callout)
            TextEditor(text: $model.command)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .frame(minHeight: 64, maxHeight: 140)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
                .accessibilityLabel(Text("Command"))
                .accessibilityHint(Text("Run by zsh as a login shell. {query} becomes what you type after a keyword, as text the shell never runs."))
            Text("Runs with zsh -l. {query} becomes what you type after a keyword, as text the shell never runs, even inside quotes; it's also in $LAUNCHGRID_QUERY.")
                .font(.caption).foregroundStyle(.secondary)
        }
        runModeField
        LabeledContent("Working folder") {
            HStack {
                Text(model.workingDirectory.isEmpty ? String(localized: "Home folder") : FileManager.default.displayName(atPath: model.workingDirectory))
                    .lineLimit(1).truncationMode(.middle)
                    .help(model.workingDirectory)
                Button("Choose…") { model.chooseWorkingDirectory() }
                    .accessibilityLabel(Text("Choose working folder"))
                if !model.workingDirectory.isEmpty {
                    Button("Use Home") { model.workingDirectory = "" }
                }
            }
        }
        if model.runMode == .background { timeoutField }
    }

    @ViewBuilder var scriptFields: some View {
        LabeledContent("Script") {
            HStack {
                Picker("Script", selection: $model.scriptName) {
                    if model.scriptName.isEmpty { Text("Choose…").tag("") }
                    if !model.scriptName.isEmpty && !model.scripts.contains(model.scriptName) {
                        Text(model.scriptName).tag(model.scriptName)
                    }
                    ForEach(model.scripts, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden()
                Button {
                    Task { await model.loadScripts() }
                } label: { Image(systemName: "arrow.clockwise") }
                .help(String(localized: "Look for scripts again"))
                .accessibilityLabel(Text("Look for scripts again"))
            }
        }
        HStack {
            Text("Scripts go in ~/Library/Application Scripts/com.sglavoie.launchgrid.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button("Open Scripts Folder") { model.openScriptsFolder() }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Arguments").font(.callout)
            TextEditor(text: $model.argumentsText)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .frame(minHeight: 44, maxHeight: 90)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(nsColor: .separatorColor)))
                .accessibilityLabel(Text("Arguments"))
                .accessibilityHint(Text("One per line. {query} becomes what you type after a keyword."))
            Text("One per line. {query} becomes what you type after a keyword.")
                .font(.caption).foregroundStyle(.secondary)
        }
        runModeField
        // Scripts stop after the default timeout: the layout keeps no timeout for them.
    }

    @ViewBuilder var runModeField: some View {
        Picker("Run", selection: $model.runMode) {
            Text("In the background").tag(RunMode.background)
            Text("In a terminal").tag(RunMode.terminal)
        }
        if model.runMode == .terminal && !model.terminalAvailable {
            Text("This version of LaunchGrid can't open scripts in a terminal. Run it in the background instead.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var timeoutField: some View {
        let timeoutText = String(localized: "\(model.timeout) s")
        Stepper(value: $model.timeout, in: 1...CodeJob.maximumTimeout, step: 10) {
            LabeledContent("Stop after", value: timeoutText)
        }
        .accessibilityLabel(Text("Stop after"))
        .accessibilityValue(Text("\(model.timeout) seconds"))
    }

    @ViewBuilder func testFields(_ draft: Action) -> some View {
        if draft.kind.takesArgument {
            if case .shortcut(_, nil) = draft.kind {
                TextField("Argument", text: $model.testArgument, prompt: Text("The Shortcut's input"))
            } else {
                TextField("Argument", text: $model.testArgument, prompt: Text("Replaces {query}"))
            }
        }
        HStack {
            Button("Test") { Task { await model.test(with: state) } }
                .accessibilityHint(Text("Runs the action as it is here, without saving it."))
            if let result = model.testResult {
                Label { Text(result) } icon: {
                    Image(systemName: model.testFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(model.testFailed ? .orange : .green)
                }
                .font(.caption)
            }
        }
        .announcing(model.testResult)
    }

    /// A symbol's name read as words ("doc.text" as "doc text").
    static func spoken(_ name: String) -> String {
        name.replacingOccurrences(of: ".", with: " ")
    }

    static func describe(_ kind: ActionKind) -> String {
        switch kind {
        case .shell(let command, _, _, _): command
        case .userScript(let file, let arguments, _): ([file] + arguments).joined(separator: " ")
        default: ""
        }
    }
}
