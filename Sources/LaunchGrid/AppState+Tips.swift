import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    var historyGrids: [Grid] { undoStack + redoStack }

    static let undoLimit = 50

    /// The search with its caret, for keyboard editing.
    var searchLine: TextLine {
        get { TextLine(text: query, caret: queryCaret) }
        set { query = newValue.text; queryCaret = newValue.caret }
    }

    /// Something the grid can do that's been tried: kept, so the first answer's flourish
    /// doesn't greet someone who has used search before (`First`).
    enum Tip: String, CaseIterable {
        case typeToSearch, holdCommand, allShortcuts, dropFile
    }

    /// The tip to show now, if any: the first not yet done.
    var currentTip: Tip? {
        Tip.allCases.first { !prefs.tipsSeen.contains($0.rawValue) }
    }

    /// Notes that a tip's advice was taken (or the tip dismissed): it doesn't show again.
    func noteTip(_ tip: Tip) {
        if !prefs.tipsSeen.contains(tip.rawValue) { prefs.tipsSeen.insert(tip.rawValue) }
    }

    /// Things done for the first time, each marked once with a flourish: the first answer
    /// shimmers and says Return copies it, the first folder and the first action run each get a
    /// message with a sparkle saying what to try next.
    enum First: String, CaseIterable {
        case answer, folder, action
    }

    /// Marks a first, once ever: returns whether it was one.
    @discardableResult
    func celebrate(_ first: First) -> Bool {
        guard !prefs.firstsSeen.contains(first.rawValue) else { return false }
        prefs.firstsSeen.insert(first.rawValue)
        celebrating = first
        celebrationCount &+= 1
        let count = celebrationCount
        switch first {
        case .answer: break
        case .folder: showToast(String(localized: "Your first folder. Click its name to rename it."), sparkles: true)
        case .action: showToast(String(localized: "Your first action ran. Give it a keyword to run it from search."), sparkles: true)
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.6))
            if self?.celebrationCount == count { self?.celebrating = nil }
        }
        return true
    }

    /// In `Preferences.firstsSeen` once the layout has been looked at for firsts already had.
    static let firstsChecked = "checked"

    /// Someone who had made folders or run actions before firsts were marked has had those
    /// firsts. Looked at once: a layout made since (by category, with its folders) is the one
    /// whose own firsts are still to come.
    func noteFirstsAlreadyHad() {
        var seen = prefs.firstsSeen
        seen.insert(Self.firstsChecked)
        if grid.pages.contains(where: { $0.items.contains { $0.folder != nil } }) { seen.insert(First.folder.rawValue) }
        if prefs.usage.entries.keys.contains(where: { $0.hasPrefix("action:") }) { seen.insert(First.action.rawValue) }
        // Search was used before: answers have likely been seen.
        if prefs.tipsSeen.contains(Tip.typeToSearch.rawValue) && !prefs.usage.entries.isEmpty { seen.insert(First.answer.rawValue) }
        if seen != prefs.firstsSeen { prefs.firstsSeen = seen }
    }

    /// A panel over the grid has the keys and the pointer: Keyboard Shortcuts or Spring Cleaning.
    var panelUp: Bool { showingShortcuts || showingSpringCleaning }

    /// Keep each damaged file under a distinct name, even after a second launch in the
    /// same second or when someone already has a file with the old timestamp-only name.
    static func recoveryFileURL(for file: URL, kind: String) -> URL {
        file.deletingPathExtension()
            .appendingPathExtension("\(kind)-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString).json")
    }

    /// Some entries of the saved layout couldn't be read and were left out: a copy of the
    /// file as it was is kept aside, as saves and backups will soon replace it with the rest.
    func keepPartlyReadFile(skipped: Int) {
        let file = store.fileURL
        let copy = Self.recoveryFileURL(for: file, kind: "partial")
        do {
            try FileManager.default.copyItem(at: file, to: copy)
            NSLog("LaunchGrid: \(skipped) entries of the grid could not be read; kept a copy at \(copy.path)")
            // The file still holds them, unchanged since loading: count it as unsaved, so the save
            // `init` schedules writes the rest back and the next launch doesn't ask again.
            savedGeneration = gridGeneration &- 1
            recoveryNotice = (
                String(localized: "Part of your layout could not be read"),
                String(localized: "\(skipped) entries in your saved layout could not be read and were left out. The file as it was is kept as \(copy.lastPathComponent)."),
                copy)
        } catch {
            // Without a copy, saving would lose the entries for good.
            NSLog("LaunchGrid: \(skipped) entries of the grid could not be read nor the file copied (\(error)); not saving over it")
            savesBlocked = true
            let message = String(localized: "\(skipped) entries in your saved layout could not be read, and the file couldn't be copied aside, so LaunchGrid won't save over it. Move \(store.url.lastPathComponent) elsewhere and your changes will be saved.")
            loadProblem = (message, store.url)
            savesBlockedDetail = message
            // The rest loaded, so the welcome window, which tells of `loadProblem`, won't open.
            recoveryNotice = (String(localized: "Part of your layout could not be read"), message, store.url)
        }
    }
}
