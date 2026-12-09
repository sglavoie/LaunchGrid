import AppKit
import SwiftUI
import LaunchGridCore

/// Creates or edits one action, in its own window like Settings, so the grid's keyboard
/// handling stays out of its fields.
struct ActionEditor: View {
    @Environment(AppState.self) var state
    @Bindable var model: ActionEditorModel
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if model.needsReview {
                    Section {
                        Label {
                            Text("This action came from a grid file. Check what it does before running it.")
                        } icon: {
                            Image(systemName: "exclamationmark.shield").foregroundStyle(.yellow)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                Section {
                    TextField("Name", text: $model.name)
                    VStack(alignment: .leading, spacing: 6) {
                        TextField("Keywords", text: $model.keywordsText, prompt: Text("gh, github"))
                            .accessibilityHint(Text("Separate keywords with commas. Typing one in search finds this action first."))
                        KeywordTokens(keywords: model.keywords)
                    }
                    Toggle("Show on grid", isOn: $model.showsOnGrid)
                        .accessibilityHint(Text("When off, the action is found only by searching."))
                }
                Section("Icon") { iconFields }
                Section {
                    Picker("Kind", selection: $model.kind) {
                        ForEach(ActionEditorModel.KindChoice.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    kindFields
                }
                if let draft = model.draft, model.kindError == nil {
                    Section("Test") { testFields(draft) }
                }
                let errors = model.errors, warnings = model.warnings
                if !errors.isEmpty || !warnings.isEmpty {
                    Section {
                        ForEach(errors, id: \.self) { WarningCaption(Text($0)) }
                        ForEach(warnings, id: \.self) { message in
                            Label { Text(message) } icon: { Image(systemName: "info.circle").foregroundStyle(.secondary) }
                                .font(.caption)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { close() }
                    .keyboardShortcut(.cancelAction)
                Button(model.isNew ? "Add Action" : "Save") {
                    if model.save(to: state) { close() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
            .padding(12)
        }
        .frame(width: 520)
        .frame(minHeight: 520, idealHeight: 640)
        .task { await model.loadShortcuts() }
        .task { await model.loadScripts() }
    }
}
