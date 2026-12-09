import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

extension AppDelegate {
    // MARK: Import / export

    #if !APP_STORE

    /// For the debug scripts: imports `url` as Settings' Import buttons do, asking first.
    func debugImport(_ url: URL, from source: String) {
        importDatabase(url, from: source) { print("imported: \($0)"); fflush(stdout) }
    }

    #endif

    @objc func importAppGrid() { importAppGrid(done: nil) }

    @objc func importLaunchpad() { importLaunchpad(done: nil) }

    /// `done` gets what happened, for Settings to show beside its buttons.
    func importAppGrid(done: (@MainActor (String) -> Void)?) {
        guard let url = LaunchpadImporter.appGridDatabaseURL else { return }
        importDatabase(url, from: "AppGrid", done: done)
    }

    func importLaunchpad(done: (@MainActor (String) -> Void)?) {
        guard let url = LaunchpadImporter.launchpadDatabaseURL else { return }
        importDatabase(url, from: "Launchpad", done: done)
    }

    /// Database imports need access to the containing folder, which covers a write-ahead log
    /// that may exist but be invisible when an open panel granted only the database file.
    /// The panel opens on that folder, so allowing it is one click.
    func readDatabase(_ url: URL, from source: String, rows: Int, columns: Int,
                              installed: [String]) async -> Result<LaunchpadImporter.Result, Error>? {
        let folder = url.deletingLastPathComponent()
        var scopedFolder: URL?
        defer { scopedFolder?.stopAccessingSecurityScopedResource() }
        if Sandbox.isActive, !(await Disk.run { Self.canListDirectory(folder) }) {
            overlay.hide(deactivate: false)
            NSApp.activate()
            let panel = NSOpenPanel()
            panel.message = String(localized: "To import your \(source) layout, allow LaunchGrid to read this folder.")
            panel.prompt = String(localized: "Allow")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.directoryURL = folder
            guard panel.runModal() == .OK, let picked = panel.url else { return nil }
            // Consume the grant attached to the selected URL before using path-based file
            // APIs, and hold it until the background copy has read the database and its WAL.
            if picked.startAccessingSecurityScopedResource() { scopedFolder = picked }
        }
        if Sandbox.isActive {
            let readable = await Disk.run {
                Self.canListDirectory(folder) && FileManager.default.isReadableFile(atPath: url.path)
            }
            guard readable else {
                showError(String(localized: "Could not import from \(source)"), String(localized: "Choose the folder that holds the \(source) database: \(folder.path)"))
                return nil
            }
        }
        return await Disk.run {
            Result {
                try LaunchpadImporter.importDatabase(at: url, rows: rows, columns: columns, installed: installed,
                                                     keeps: LaunchpadImporter.isLastingCopy) { id in
                    NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.path
                }
            }
        }
    }

    /// Actually listing the folder checks sandbox access. A file-only grant can make the
    /// database readable while `fileExists` reports a sibling WAL as absent.
    nonisolated static func canListDirectory(_ url: URL) -> Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: url.path)) != nil
    }

    /// Asks before replacing a grid that has apps on it, as loading a grid file does, once the
    /// database is read: there may be nothing in it to import.
    func importDatabase(_ url: URL, from source: String,
                                done: (@MainActor (String) -> Void)? = nil,
                                finished: (@MainActor () -> Void)? = nil) {
        let rows = state.grid.rows, columns = state.grid.columns
        let installed = state.installed.map(\.path)
        Task {
            defer { finished?() }
            // Reading the database and asking Launch Services about every app can take a while.
            guard let outcome = await readDatabase(url, from: source, rows: rows, columns: columns,
                                                  installed: installed) else { return }
            switch outcome {
            case .failure(let error):
                showError(String(localized: "Could not import from \(source)"), error.localizedDescription)
            case .success(let result):
                guard result.imported > 0 else {
                    showError(String(localized: "Nothing to import"), String(localized: "No apps in the \(source) layout could be found on this Mac."))
                    return
                }
                if Self.shouldConfirmReplacingLayout(state) {
                    overlay.hide(deactivate: false)
                    NSApp.activate()
                    let alert = NSAlert()
                    alert.messageText = String(localized: "Replace your layout with the one from \(source)?")
                    alert.informativeText = String(localized: "Your current pages and folders will be replaced by the \(result.imported) apps found in the \(source) layout. ⌘Z in the grid undoes it.")
                    alert.addButton(withTitle: String(localized: "Replace"))
                    alert.addButton(withTitle: String(localized: "Cancel"))
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                }
                state.replaceGrid(AppState.keepingExclusions(state.grid.removedBundleIDs, in: result.grid, installed: state.selectableApps),
                                  keepingActions: true)
                // Whole sentences, so a translation can order them its own way.
                let (n, skipped, twice) = (result.imported, result.skipped.count, result.duplicates.count)
                var message = switch (skipped > 0, twice > 0) {
                case (false, false): String(localized: "Imported \(n) apps from \(source)")
                case (true, false): String(localized: "Imported \(n) apps from \(source); skipped \(skipped) not installed")
                case (false, true): String(localized: "Imported \(n) apps from \(source); skipped \(twice) listed twice")
                case (true, true): String(localized: "Imported \(n) apps from \(source); skipped \(skipped) not installed and \(twice) listed twice")
                }
                // Entries of a damaged database whose app record is missing.
                if result.unreadable > 0 { message += String(localized: "; left out \(result.unreadable) unreadable entries") }
                state.showToast(message)
                done?(message)
                closeFirstRunIfDone()
            }
        }
    }

    /// From the menu bar there's nothing in view to confirm the save in; the grid says so next time it opens.
    @objc func saveGridFileFromMenu() {
        saveGridFile { [weak self] url in self?.state.showToast(String(localized: "Saved \(url.lastPathComponent)")) }
    }

    /// Saves the layout to a file the person picks; `done` gets where, unless cancelled or failed.
    func saveGridFile(done: @escaping @MainActor (URL) -> Void) {
        overlay.hide(deactivate: false)
        NSApp.activate()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.launchGridLayout]
        panel.nameFieldStringValue = String(localized: "LaunchGrid Layout") + ".launchgrid"
        // A grid file gets shared: commands stay out of it unless asked for.
        var include: NSButton?
        if state.grid.hasCommands {
            let box = NSButton(checkboxWithTitle: String(localized: "Include commands and scripts"), target: nil, action: nil)
            box.state = .off
            box.setAccessibilityHelp(String(localized: "When off, commands and scripts are saved as placeholders with their names and icons."))
            let holder = NSView(frame: NSRect(x: 0, y: 0, width: box.fittingSize.width + 40, height: box.fittingSize.height + 16))
            box.frame.origin = NSPoint(x: 20, y: 8)
            holder.addSubview(box)
            panel.accessoryView = holder
            include = box
        }
        #if !APP_STORE
        if let preset = DebugScript.includeCommandsAnswer { include?.state = preset ? .on : .off }
        #endif
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let grid = include == nil || include?.state == .on ? state.grid : state.grid.removingCommands()
        Task {
            // Off the main thread: a stalled network or USB volume mustn't hang the app.
            let written = await Disk.run { Result { try GridStore.encode(grid).write(to: url, options: .atomic) } }
            switch written {
            case .success: done(url)
            case .failure(let error): showError(String(localized: "Could not save the grid file"), error.localizedDescription)
            }
        }
    }

    /// The layout a grid file someone opened goes in as: every action in it needs review
    /// before it runs. One with commands, scripts or links to other apps is shown first, each
    /// in full, to keep for review or leave out. Nil when they cancel loading.
    func reviewActions(in grid: Grid, name: String) -> Grid? {
        guard grid.needsActionReview else { return grid.applyingReview(.keepForReview) }
        let entries = grid.actionReview
        overlay.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "“\(name)” contains commands, links to other apps or files that run")
        alert.informativeText = String(localized: "Nothing in it has run. Actions you keep don't run until you've checked them in the editor. Remove Them leaves out the commands, scripts, links to other apps and files that run something, listed first.")
        alert.accessoryView = Self.reviewList(entries)
        alert.addButton(withTitle: String(localized: "Keep for Review"))
        alert.addButton(withTitle: String(localized: "Remove Them"))
        let cancel = alert.addButton(withTitle: String(localized: "Cancel Loading"))
        cancel.keyEquivalent = "\u{1b}"
        let answer: NSApplication.ModalResponse
        #if !APP_STORE
        if let preset = DebugScript.reviewAnswer {
            print("review: \(entries.map { "\($0.isRunnableCode ? "!" : "-")\($0.action.name)=\($0.detail)" })")
            fflush(stdout)
            answer = preset
        } else {
            answer = alert.runModal()
        }
        #else
        answer = alert.runModal()
        #endif
        switch answer {
        case .alertFirstButtonReturn: return grid.applyingReview(.keepForReview)
        case .alertSecondButtonReturn: return grid.applyingReview(.removeRunnable)
        default: return nil
        }
    }

    /// Each action's name and what it does in full, the commands, scripts and app links first.
    static func reviewList(_ entries: [ActionReviewEntry]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        let width: CGFloat = 380
        func add(_ heading: String, _ group: [ActionReviewEntry]) {
            guard !group.isEmpty else { return }
            let title = NSTextField(labelWithString: heading)
            title.font = .boldSystemFont(ofSize: NSFont.smallSystemFontSize)
            title.textColor = .secondaryLabelColor
            stack.addArrangedSubview(title)
            for entry in group {
                let name = NSTextField(labelWithString: entry.name)
                name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
                let detail = NSTextField(wrappingLabelWithString: entry.detail)
                detail.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                detail.isSelectable = true
                detail.preferredMaxLayoutWidth = width - 16
                detail.setAccessibilityLabel(String(localized: "\(entry.name): \(entry.detail)"))
                stack.addArrangedSubview(name)
                stack.addArrangedSubview(detail)
                stack.setCustomSpacing(2, after: name)
            }
        }
        add(String(localized: "Commands, scripts and links to other apps"), entries.filter(\.isRunnableCode))
        add(String(localized: "Also kept for review"), entries.filter { !$0.isRunnableCode })
        stack.translatesAutoresizingMaskIntoConstraints = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 10))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = false
        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalToConstant: width - 4),
        ])
        document.layoutSubtreeIfNeeded()
        scroll.frame.size.height = min(260, document.fittingSize.height + 4)
        return scroll
    }

    /// Scroll content laid out from the top.
    final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    @objc func loadGridFile() {
        loadGridFile(done: nil)
    }

    /// `done` gets what happened, for Settings to show beside its buttons.
    func loadGridFile(done: (@MainActor (String) -> Void)?) {
        overlay.hide(deactivate: false)
        NSApp.activate()
        let panel = NSOpenPanel()
        // Layouts and previous-save `.bak` files, plus SQLite databases for the importer:
        // `.agrid` files and copies of a Launchpad or AppGrid database. Their live,
        // extension-less `db` files are imported from the Import menu instead.
        panel.allowedContentTypes = [.launchGridLayout, .json]
            + ["bak", "agrid", "db", "sqlite", "sqlite3"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openLayout(url, done: done)
    }

    /// What a file opened as a layout holds.
    enum OpenedLayout {
        /// With how many of its entries couldn't be read and are left out.
        case grid(Grid, skipped: Int)
        /// A Launchpad or AppGrid database (or an `.agrid` file), for the importer.
        case database
    }

    /// Reads and checks a layout file; nil, after saying why, when it can't be loaded.
    func readLayout(at url: URL) async -> OpenedLayout? {
        let outcome = await Disk.run {
            Result { () throws -> OpenedLayout in
                let data = try Data(contentsOf: url)
                if data.prefix(16) == Data("SQLite format 3\0".utf8) { return .database }
                let (grid, skipped) = try GridStore.decodeCountingSkipped(data)
                return .grid(grid, skipped: skipped)
            }
        }
        switch outcome {
        case .success(let layout): return layout
        case .failure(let error):
            showError(String(localized: "Could not load the grid file"), error.localizedDescription)
            return nil
        }
    }

    func closeFirstRunIfDone() {
        if state.hasGridFile { windows["firstRun"]?.close() }
    }

    func showRecoveryNotice(_ title: String, _ message: String, file: URL) {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Show in Finder"))
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.activateFileViewerSelecting([file]) }
    }

    /// A failed save, with what can be done about it while LaunchGrid runs: keep a copy of
    /// the layout elsewhere, or look at the folder it couldn't be saved in.
    func showSaveFailure(_ title: String, _ detail: String) {
        overlay?.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "OK"))
        alert.addButton(withTitle: String(localized: "Save Layout Elsewhere…"))
        alert.addButton(withTitle: String(localized: "Show Data Folder"))
        switch alert.runModal() {
        case .alertSecondButtonReturn: saveGridFileFromMenu()
        case .alertThirdButtonReturn: state.showDataFolder()
        default: break
        }
    }

    func showError(_ title: String, _ detail: String) {
        // After slow work the grid may be up again: the alert would open behind it.
        overlay?.hide(deactivate: false)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.runModal()
    }
}
