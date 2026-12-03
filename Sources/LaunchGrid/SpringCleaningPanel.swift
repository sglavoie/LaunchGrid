import AppKit
import SwiftUI
import LaunchGridCore

// Spring cleaning: tiles not used for a while slowly lose their colour, and a panel over the
// grid lists what's gone unused for the period chosen, to put away in the attic (a folder at the
// end of the grid) or remove. What counts as a use is only what LaunchGrid saw: an open from
// here, or an app seen running however it was opened (`LastUse`). Nothing is read from the disk.

extension AppState {
    // MARK: Counting

    /// Starts counting for what's new on the grid and marks what left it (`LastUse.track`).
    /// Before the first layout there's nothing to count.
    func trackLastUse() {
        guard hasGridFile else { return }
        var keys = Set(grid.allSearchItems.compactMap(Usage.key(for:)))
        // An app away while it updates is still on the grid.
        keys.formUnion(grid.recentlyPruned.compactMap { Usage.key(for: .app($0.app)) })
        var last = prefs.lastUse
        if last.track(keys, usage: prefs.usage, at: clock()) { prefs.lastUse = last }
    }

    /// Notes items as in use now: opened from here.
    func noteInUse(_ items: [GridItem]) {
        let keys = items.compactMap(Usage.key(for:)).filter { prefs.lastUse.mark(for: $0) != nil }
        guard !keys.isEmpty else { return }
        var last = prefs.lastUse
        if last.noteUsed(keys, at: clock()) { prefs.lastUse = last }
    }

    /// Notes the running apps on the grid as in use now, however they were opened.
    func noteRunningInUse() {
        noteInUse(grid.allApps.filter(isRunning).map(GridItem.app))
    }

    // MARK: Fading

    /// Moves `cleaningDay` on when the day has changed.
    func refreshCleaningDay() {
        let day = Int(clock().timeIntervalSinceReferenceDate / (24 * 3600))
        if day != cleaningDay { cleaningDay = day }
    }

    /// How far `item`'s tile has faded, 0 to 1: not for folders, kept items or running apps,
    /// nor with Settings › Appearance › Fade unused apps off.
    func cleaningFade(_ item: GridItem) -> Double {
        guard prefs.fadeUnused, hasGridFile, let key = Usage.key(for: item),
              !prefs.keptFromCleaning.contains(key),
              let mark = prefs.lastUse.mark(for: key), mark.away == nil else { return 0 }
        if case .app(let app) = item, isRunning(app) { return 0 }
        _ = cleaningDay
        return SpringCleaning.fade(since: mark.date, period: prefs.cleaningPeriod.interval, now: clock())
    }

    // MARK: The panel

    /// What's gone unused for the period chosen, the longest unused first. Running apps are in
    /// use, however long ago they were opened.
    var cleaningCandidates: [SpringCleaning.Candidate] {
        SpringCleaning.candidates(in: grid, lastUse: prefs.lastUse, kept: prefs.keptFromCleaning,
                                  attic: prefs.atticFolderID, period: prefs.cleaningPeriod.interval, now: clock())
            .filter { candidate in
                if case .app(let app) = candidate.item { return !isRunning(app) }
                return true
            }
    }

    /// The attic, while it's on the grid.
    var attic: Folder? { prefs.atticFolderID.flatMap { grid.folder($0) } }

    /// Opens the Spring Cleaning panel over the grid, closing what would sit over it, with
    /// every row ticked.
    func showSpringCleaning() {
        if openFolderID != nil { closeFolder() }
        showingShortcuts = false
        textEdit = nil
        cleaningUnticked = []
        showingSpringCleaning = true
    }

    /// The rows ticked in the panel, what Return and the buttons act on.
    var cleaningTicked: [UUID] {
        cleaningCandidates.map(\.id).filter { !cleaningUnticked.contains($0) }
    }

    /// Puts items away in the attic, one undo step, and goes to its page to show where they went.
    func moveToAttic(_ ids: [UUID]) {
        let name = String(localized: "Attic")
        let current = prefs.atticFolderID
        var atticID: UUID?
        withAnimation(isShown ? Self.dragMotion(.spring(response: 0.38, dampingFraction: 0.84)) : nil) {
            apply { g in g.removingEmptiedPages { atticID = $0.moveToAttic(ids, attic: current, name: name) } }
        }
        guard let atticID, let folder = grid.folder(atticID) else { return }
        prefs.atticFolderID = atticID
        selection.subtract(ids)
        showingSpringCleaning = false
        if query.isEmpty, let location = grid.locate(atticID) { goToPage(location.page) }
        let moved = ids.filter { folder.itemIDs.contains($0) }.count
        showToast(moved == 1 ? String(localized: "Put 1 item away in \(folder.name) — ⌘Z to undo")
                  : String(localized: "Put \(moved) items away in \(folder.name) — ⌘Z to undo"), undoable: true)
    }

    /// Removes items from the grid, as ⌫ does, and closes the panel.
    func removeUnused(_ ids: [UUID]) {
        let present = ids.filter { grid.item($0) != nil }
        guard !present.isEmpty else { return }
        showingSpringCleaning = false
        remove(present)
    }

    /// Never offers or fades `key` again, until offered again from the panel.
    func keepFromCleaning(_ key: String) {
        prefs.keptFromCleaning.insert(key)
    }
}

/// The Spring Cleaning panel: what's gone unused for the period chosen, each with when it was
/// last used and where it is, ticked to put away in the attic or remove. Esc, Return (puts the
/// ticked ones away), or a click outside closes it.
struct SpringCleaningPanel: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        let candidates = state.cleaningCandidates
        let unticked = state.cleaningUnticked
        let ticked = candidates.filter { !unticked.contains($0.id) }.map(\.id)
        let high = contrast == .increased
        VStack(alignment: .leading, spacing: 0) {
            header
            if candidates.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(candidates) { candidate in
                            CleaningRow(candidate: candidate, ticked: !unticked.contains(candidate.id)) {
                                if unticked.contains(candidate.id) { state.cleaningUnticked.remove(candidate.id) }
                                else { state.cleaningUnticked.insert(candidate.id) }
                            } keep: {
                                withAnimation(.easeOut(duration: 0.2)) { state.keepFromCleaning(candidate.key) }
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .frame(maxHeight: 420)
                .scrollIndicators(.automatic)
            }
            footer(ticked: ticked, any: !candidates.isEmpty)
        }
        .foregroundStyle(.white)
        .frame(width: 560)
        .glassSurface(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(high ? 0.6 : 0.35), radius: 24, y: 8)
        .padding(40)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Spring Cleaning")
    }

    private var header: some View {
        @Bindable var prefs = state.prefs
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "leaf")
                    .font(.system(size: 17, weight: .medium))
                Text("Spring Cleaning")
                    .font(.system(size: 17, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button {
                    state.showingSpringCleaning = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 22, height: 22)
                        .background(.white.opacity(0.14), in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Close (esc)")
                .accessibilityLabel("Close")
            }
            HStack(spacing: 6) {
                Text("Not opened for")
                Picker("Not opened for", selection: $prefs.cleaningPeriod) {
                    ForEach(SpringCleaning.Period.allCases) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
            }
            .font(.system(size: 13))
            .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.75))
        }
        .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 12)
    }

    private var empty: some View {
        let since = state.prefs.lastUseSince
        let period = state.prefs.cleaningPeriod
        let counting = state.clock().timeIntervalSince(since) < period.interval
        return VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 30, weight: .light))
                .symbolRenderingMode(.hierarchical)
            Text("Nothing to tidy")
                .font(.system(size: 15, weight: .semibold))
            Text(counting
                 ? "LaunchGrid began noting what you use on \(since.formatted(date: .long, time: .omitted)). What goes unused for \(period.duration) will show here, fading on the grid meanwhile."
                 : "Everything on the grid was used within \(period.duration).")
                .font(.system(size: 13))
                .multilineTextAlignment(.center)
                .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.75))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 40).padding(.vertical, 28)
    }

    private func footer(ticked: [UUID], any: Bool) -> some View {
        let kept = state.prefs.keptFromCleaning.count
        return HStack(spacing: 10) {
            if kept > 0 {
                Button(kept == 1 ? "1 kept · Offer Again" : "\(kept) kept · Offer Again") {
                    withAnimation(.easeOut(duration: 0.2)) { state.prefs.keptFromCleaning = [] }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(contrast == .increased ? 1 : 0.7))
                .help("Offer the items you kept again, and let them fade")
            }
            Spacer()
            if any {
                Button("Remove from Grid") { state.removeUnused(ticked) }
                    .buttonStyle(PillButtonStyle())
                    .disabled(ticked.isEmpty)
                    .help("Remove the ticked items, as ⌫ does; Add Missing Apps brings them back")
                Button(ticked.count == 1 ? "Put 1 Away" : "Put \(ticked.count) Away") { state.moveToAttic(ticked) }
                    .buttonStyle(PillButtonStyle(prominent: true))
                    .disabled(ticked.isEmpty)
                    .help("Move the ticked items into the attic, a folder at the end of the grid (return)")
            } else {
                Button("Done") { state.showingSpringCleaning = false }
                    .buttonStyle(PillButtonStyle(prominent: true))
            }
        }
        .padding(.horizontal, 22).padding(.top, 12).padding(.bottom, 18)
    }
}

/// One unused item: a tick, its icon as faded as its tile, its name, when it was last used and
/// where it is; Keep and Show in Finder on the right.
private struct CleaningRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorSchemeContrast) private var contrast
    let candidate: SpringCleaning.Candidate
    let ticked: Bool
    let toggle: () -> Void
    let keep: () -> Void
    @State private var hovered = false

    var body: some View {
        let high = contrast == .increased
        HStack(spacing: 12) {
            Button(action: toggle) {
                Image(systemName: ticked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(ticked ? Color.white : Color.white.opacity(0.6), ticked ? Color.accentColor : Color.clear)
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ticked ? "Ticked" : "Not ticked")
            icon
                .frame(width: 34, height: 34)
                .saturation(ticked ? 0.15 : 1)
                .opacity(ticked ? 0.75 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: candidate.item.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(high ? 0.95 : 0.65))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button("Keep", action: keep)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.white.opacity(high ? 0.3 : 0.14), in: Capsule())
                    .help("Keep it: never offered here again, and its tile keeps its colour")
                if state.fileURL(of: candidate.item) != nil {
                    Button {
                        state.showInFinder(candidate.item)
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 24)
                            .background(.white.opacity(high ? 0.3 : 0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Show in Finder, to move it to the Bin there")
                    .accessibilityLabel("Show in Finder")
                }
            }
            .opacity(hovered || high ? 1 : 0.55)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(.white.opacity(hovered ? 0.08 : 0)))
        .contentShape(Rectangle())
        .onTapGesture(perform: toggle)
        .onHover { hovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: "\(candidate.item.title), \(detail)"))
    }

    @ViewBuilder private var icon: some View {
        switch candidate.item {
        case .app(let app): AppIcon(path: app.path, size: 34)
        case .action(let action): ActionTile(action: action, size: 34)
        case .folder(let folder): FolderIcon(folder: folder, size: 34)
        }
    }

    /// "Last opened 5 months ago · Page 3" or "Not opened since 3 Sept 2026 · In Utilities".
    private var detail: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let ago = formatter.localizedString(for: candidate.since, relativeTo: state.clock())
        // Never opened since counting began: since when, as "3 months ago" would hide that it
        // may have gone unused far longer.
        let when = candidate.everUsed ? String(localized: "Last opened \(ago)")
            : String(localized: "Not opened since \(candidate.since.formatted(date: .abbreviated, time: .omitted))")
        let title = state.grid.pages.indices.contains(candidate.page) ? state.grid.pages[candidate.page].title : nil
        let page = title.map { String(localized: "On \($0)") } ?? String(localized: "Page \(candidate.page + 1)")
        let place = candidate.folderName.map { String(localized: "In \($0)") } ?? page
        return "\(when) · \(place)"
    }
}

extension SpringCleaning.Period {
    var label: String {
        switch self {
        case .oneMonth: String(localized: "A Month")
        case .threeMonths: String(localized: "3 Months")
        case .sixMonths: String(localized: "6 Months")
        case .oneYear: String(localized: "A Year")
        }
    }

    /// For a sentence: "unused for 3 months".
    var duration: String {
        switch self {
        case .oneMonth: String(localized: "a month")
        case .threeMonths: String(localized: "3 months")
        case .sixMonths: String(localized: "6 months")
        case .oneYear: String(localized: "a year")
        }
    }
}

/// A tile that hasn't been used for a while losing its colour: grey and a little dimmer the longer
/// it goes unused (`SpringCleaning.fade`). Under the pointer or the keyboard focus it gets most
/// of its colour back, so it's still easy to see what it is.
struct UnusedFade: ViewModifier {
    let amount: Double
    let lifted: Bool

    func body(content: Content) -> some View {
        let shown = lifted ? amount * 0.25 : amount
        content
            .saturation(1 - 0.85 * shown)
            .opacity(1 - 0.3 * shown)
            .animation(.easeOut(duration: 0.25), value: shown)
    }
}
