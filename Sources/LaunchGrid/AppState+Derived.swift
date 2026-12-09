import AppKit
import Observation
import SwiftUI
import LaunchGridCore

extension AppState {
    // MARK: Derived

    /// Every match, best first. Cached per query and grid: several views and the key
    /// handler read it on each keystroke.
    var allSearchResults: [Search.Match] {
        // Read both through observation so views still track them on a cache hit.
        let q = query, g = grid, u = usageGeneration, panes = prefs.searchSettingsPanes
        if let c = searchCache, c.query == q, c.generation == gridGeneration, c.usage == u, c.panes == panes { return c.results }
        let results = rankedResults(in: g, query: q, panes: panes)
        searchCache = (q, gridGeneration, u, panes, results)
        return results
    }

    /// Search's matches in `grid`, ranked with what's opened most and lately among equals,
    /// then the System Settings panes that match (`SettingsPane.matches`), after everything
    /// in the grid so they never push an app aside.
    func rankedResults(in grid: Grid, query: String, panes: Bool) -> [Search.Match] {
        let usage = prefs.usage, now = Date()
        let found = Search.results(in: grid.allSearchItems, query: query, usage: { usage.score($0, at: now) })
            + AppCommand.matches(query).map { Search.Match(item: .action($0.action)) }
        guard panes else { return found }
        let matched = SettingsPane.matches(query, in: SettingsPaneCatalog.available)
            .map { Search.Match(item: .action($0.action)) }
        // Among the panes, the ones opened most first; otherwise as matched.
        let ranked = matched.enumerated().sorted { a, b in
            let (ua, ub) = (usage.score(a.element.item, at: now), usage.score(b.element.item, at: now))
            return ua != ub ? ua > ub : a.offset < b.offset
        }.map(\.element)
        return found + ranked
    }

    /// Works out `suggestions` for this show: the items opened most around this time of day,
    /// among those still in the layout (or System Settings panes), when the row is turned on.
    func refreshSuggestions(at date: Date = Date()) {
        guard prefs.showSuggestions else {
            if !suggestions.isEmpty { suggestions = [] }
            if !recents.isEmpty { recents = [] }
            predictedID = nil
            return
        }
        var byKey: [String: GridItem] = [:]
        for item in grid.allSearchItems { if let key = Usage.key(for: item), byKey[key] == nil { byKey[key] = item } }
        for pane in SettingsPaneCatalog.available {
            let item = GridItem.action(pane.action)
            if let key = Usage.key(for: item) { byKey[key] = item }
        }
        let found = prefs.usage.suggestions(at: date, limit: 12).compactMap { byKey[$0] }.prefix(5)
        let ids = found.map(\.id)
        if ids != suggestions.map(\.id) { suggestions = Array(found) }
        // Kept to the grid's own items: a System Settings pane is search's.
        let paneIDs = Set(SettingsPaneCatalog.available.map(\.action.id))
        let latest = prefs.usage.recent(limit: 24).compactMap { byKey[$0] }
            .filter { $0.action.map { !paneIDs.contains($0.id) } ?? true }
        if latest.map(\.id) != recents.map(\.id) { recents = latest }
        // A grid item only: a System Settings pane has no tile to focus.
        let predicted = prefs.usage.prediction(at: date).flatMap { byKey[$0] }
        predictedID = predicted.flatMap { paneIDs.contains($0.id) ? nil : $0.id }
    }

    /// As the grid shows: the keyboard focus on the predicted item (`predictedID`) when it's a
    /// tile on the page shown, so Return opens it. Not over a search, a folder or the tour.
    func focusPrediction() {
        guard query.isEmpty, openFolderID == nil, !editing, tourStep == nil, focusIndex == nil,
              let id = predictedID, let i = currentItems.firstIndex(where: { $0.id == id }) else { return }
        focusIndex = i
    }

    /// A sum, a conversion, a time elsewhere, a colour, a date and so on worked out from what was typed (`Answer`),
    /// shown under the search field; Return copies it.
    var searchAnswer: Answer? {
        let q = query
        if let c = answerCache, c.query == q { return c.answer }
        let answer = q.isEmpty ? nil : Answer.answer(for: q)
        answerCache = (q, answer)
        return answer
    }

    /// Copies the answer, from Return or a click on it.
    func copyAnswer() {
        guard let answer = searchAnswer else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(answer.value, forType: .string)
        showToast(String(localized: "Copied \(answer.value)"))
        tourDid(.copiedAnswer)
    }

    /// Where `item` is on disk, for Show in Finder and Quick Look: an app, or the file a File
    /// action opens. None for a folder or another kind of action.
    func fileURL(of item: GridItem) -> URL? {
        switch grid.item(item.id) ?? item {
        case .app(let a): URL(fileURLWithPath: a.path)
        case .action(let a): if case .openFile(let path, _) = a.kind { FileAccess.url(for: path) } else { nil }
        case .folder: nil
        }
    }

    /// Shows `item` in Finder (⌘Return, or its menu), which comes forward as an opened app does.
    func showInFinder(_ item: GridItem) {
        guard let url = fileURL(of: item) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        // An app opened behind mustn't cover it.
        onHideForLaunch()
    }

    /// With nothing found, the actions that take an argument, to run with what was typed:
    /// the most used first, at most three.
    var noResultSuggestions: [Action] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty, allSearchResults.isEmpty else { return [] }
        let usage = prefs.usage
        return grid.allActions
            .filter { $0.kind.takesArgument && !$0.needsReview && unavailableReason($0) == nil }
            .sorted { a, b in
                let (ua, ub) = (usage.score(.action(a)), usage.score(.action(b)))
                if ua != ub { return ua > ub }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            .prefix(3)
            .map { $0 }
    }

    /// The line under the top hit's name: what it is, where it is and when LaunchGrid last
    /// opened it ("Running · In Writing · Opened 2 hours ago"). Nil with nothing to say.
    func searchContext(_ item: GridItem, now: Date = Date()) -> String? {
        var parts: [String] = []
        switch item {
        case .app(let app):
            if isNew(app) { parts.append(String(localized: "New")) }
            if isRunning(app) { parts.append(String(localized: "Running")) }
        case .folder(let f):
            parts.append(f.actions.isEmpty ? String(localized: "\(f.items.count) apps") : String(localized: "\(f.items.count) items"))
        case .action(let a):
            if SettingsPane.pane(for: a.id) != nil { return String(localized: "System Settings") }
            if AppCommand.command(for: a.id) != nil { return "LaunchGrid" }
            parts.append(ActionEditorModel.KindChoice(a.kind).title)
        }
        if let loc = grid.locate(item.id), loc.folderIndex != nil, let folder = grid.item(at: ItemLocation(page: loc.page, index: loc.index))?.folder {
            parts.append(String(localized: "In \(folder.name)"))
        }
        if let opened = prefs.usage.lastOpened(item) {
            if now.timeIntervalSince(opened) < 60 {
                parts.append(String(localized: "Opened just now"))
            } else {
                let formatter = RelativeDateTimeFormatter()
                formatter.unitsStyle = .full
                let ago = formatter.localizedString(for: min(opened, now), relativeTo: now)
                parts.append(String(localized: "Opened \(ago)"))
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var searchPageCount: Int {
        SearchLayout.pageCount(results: allSearchResults.count, grid: grid)
    }

    /// The matches shown on the current search page: the first holds the top hit on a row of
    /// its own (`SearchLayout`), so one row fewer besides it.
    var searchResults: [Search.Match] {
        Array(allSearchResults.dropFirst(SearchLayout.pageStart(searchPage, grid: grid))
            .prefix(SearchLayout.capacity(page: searchPage, grid: grid)))
    }

    func goToSearchPage(_ page: Int) {
        let next = max(0, min(page, searchPageCount - 1))
        guard next != searchPage else { return }
        searchPage = next
        focusIndex = focusIndex.map { min($0, searchResults.count - 1) }
    }

    var openFolder: Folder? { openFolderID.flatMap { grid.folder($0) } }

    /// Clears the search (Esc, emptying it, a click on the background), reopening the folder
    /// it started in.
    func endSearch() {
        let folder = folderBeforeSearch
        if let folder, grid.folder(folder.id) != nil {
            // Reopen before clearing the query, so its visible selection stays selected.
            // A rescan meanwhile can have moved it to another page number.
            openFolder(folder.id)
            let pages = FolderLayout.pageCount(apps: openFolder?.items.count ?? 0, grid: grid)
            folderPage = min(folder.page, pages - 1)
        }
        query = ""
    }

    var currentItems: [GridItem] {
        grid.pages.indices.contains(currentPage) ? grid.pages[currentPage].items : []
    }
}
