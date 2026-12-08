import Foundation
import Testing
@testable import LaunchGridCore

@Suite struct SpringCleaningTests {
    let day: TimeInterval = 24 * 3600
    let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func key(_ a: AppRef) -> String { Usage.key(for: .app(a))! }

    // MARK: LastUse

    @Test func countingBeginsWhenAnItemIsFirstSeen() {
        let a = app("A")
        var last = LastUse()
        check(last.track([key(a)], at: start))
        #expect(last.mark(for: key(a)) == .init(at: start.timeIntervalSinceReferenceDate, used: false))
        // Seen again later, it keeps the time counting began.
        check(!last.track([key(a)], at: start.addingTimeInterval(10 * day)))
        #expect(last.mark(for: key(a))?.date == start)
    }

    @Test func countingBeginsAtWhatLaunchGridOpenedEarlier() {
        let a = app("A"), b = app("B")
        var usage = Usage()
        usage.record(.app(a), at: start.addingTimeInterval(-40 * day))
        var last = LastUse()
        last.track([key(a), key(b)], usage: usage, at: start)
        #expect(last.mark(for: key(a)) == .init(at: start.addingTimeInterval(-40 * day).timeIntervalSinceReferenceDate, used: true))
        #expect(last.mark(for: key(b))?.used == false)
    }

    @Test func carriesOnForWhatComesBackSoonAndStartsAgainLater() {
        let a = app("A"), b = app("B")
        var last = LastUse()
        last.track([key(a), key(b)], at: start)
        // B removed, then put back with ⌘Z: it keeps its time.
        check(last.track([key(a)], at: start.addingTimeInterval(50 * day)))
        #expect(last.mark(for: key(b))?.away != nil)
        last.track([key(a), key(b)], at: start.addingTimeInterval(50 * day + 60))
        #expect(last.mark(for: key(b)) == .init(at: start.timeIntervalSinceReferenceDate, used: false))
        // Away for days (uninstalled, then installed again), it starts again.
        last.track([key(a)], at: start.addingTimeInterval(60 * day))
        last.track([key(a), key(b)], at: start.addingTimeInterval(65 * day))
        #expect(last.mark(for: key(b))?.date == start.addingTimeInterval(65 * day))
        // Away for longer than a month, it's forgotten.
        last.track([key(a)], at: start.addingTimeInterval(70 * day))
        last.track([key(a)], at: start.addingTimeInterval(101 * day))
        #expect(last.mark(for: key(b)) == nil)
    }

    @Test(arguments: [2, 32]) func returningAppStartsFreshDespiteOldLaunchHistory(daysAway: Int) {
        let app = app("A")
        let keys: Set = [key(app)]
        var usage = Usage()
        usage.record(.app(app), at: start.addingTimeInterval(-40 * day))
        var last = LastUse()
        last.track(keys, usage: usage, at: start)
        last.track([], usage: usage, at: start)

        let returned = start.addingTimeInterval(Double(daysAway) * day)
        last.track([], usage: usage, at: returned)
        last = LastUse(propertyList: last.propertyList)
        last.track(keys, usage: usage, at: returned)

        #expect(last.mark(for: key(app)) == .init(at: returned.timeIntervalSinceReferenceDate, used: false))
    }

    @Test func aUseWithinTheHourIsNotWrittenAgain() {
        let a = app("A")
        var last = LastUse()
        last.track([key(a)], at: start)
        check(last.noteUsed([key(a)], at: start))
        check(!last.noteUsed([key(a)], at: start.addingTimeInterval(LastUse.step - 1)))
        check(last.noteUsed([key(a)], at: start.addingTimeInterval(LastUse.step)))
        #expect(last.mark(for: key(a))?.date == start.addingTimeInterval(LastUse.step))
        // A clock set back is written down, so the record can't stay stuck in the future.
        check(last.noteUsed([key(a)], at: start))
    }

    @Test func roundTripsThroughAPropertyList() {
        var last = LastUse()
        last.track(["app:x", "action:y"], at: start)
        last.noteUsed(["app:x"], at: start.addingTimeInterval(day))
        #expect(LastUse(propertyList: last.propertyList) == last)
        // Junk is skipped.
        last.track(["action:y"], at: start.addingTimeInterval(2 * day))
        #expect(last.mark(for: "app:x")?.away != nil)
        #expect(LastUse(propertyList: last.propertyList) == last)
        let read = LastUse(propertyList: ["app:x": [1.0, 1.0], "bad": [Double.nan, 0], "short": [1.0], "s": "x"])
        #expect(read.marks.keys.sorted() == ["app:x"])
    }

    // MARK: Candidates and fading

    @Test func offersWhatWentUnusedForThePeriodLongestFirst() {
        let a = app("A"), b = app("B"), c = app("C"), d = app("D")
        let folder = Folder(name: "Tools", apps: [c, d])
        let g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(a), .app(b), .folder(folder)])])
        var last = LastUse()
        last.track([key(a), key(b), key(c)], at: start)          // D: never seen, not counted yet
        last.noteUsed([key(a)], at: start.addingTimeInterval(20 * day))
        let now = start.addingTimeInterval(100 * day)
        let found = SpringCleaning.candidates(in: g, lastUse: last, period: 90 * day, now: now)
        #expect(found.map(\.item.title) == ["B", "C"])
        #expect(found[1].folderName == "Tools")
        #expect(found.allSatisfy { !$0.everUsed })
        // A longer period still includes A's last use, 80 days back.
        let month = SpringCleaning.candidates(in: g, lastUse: last, period: 30 * day, now: now)
        #expect(month.map(\.item.title) == ["B", "C", "A"])
        #expect(month[2].everUsed)
    }

    @Test func leavesOutWhatsKeptAndWhatsInTheAttic() {
        let a = app("A"), b = app("B"), c = app("C")
        let attic = Folder(name: "Attic", apps: [c])
        let g = Grid(rows: 2, columns: 3, pages: [Page(items: [.app(a), .app(b), .folder(attic)])])
        var last = LastUse()
        last.track([key(a), key(b), key(c)], at: start)
        let now = start.addingTimeInterval(400 * day)
        let found = SpringCleaning.candidates(in: g, lastUse: last, kept: [key(a)], attic: attic.id,
                                              period: 90 * day, now: now)
        #expect(found.map(\.item.title) == ["B"])
    }

    @Test func actionsCountToo() {
        let action = Action(name: "Deploy", kind: .openURL(template: "https://example.com"))
        let g = Grid(rows: 1, columns: 3, pages: [Page(items: [.action(action)])])
        var last = LastUse()
        last.track([Usage.key(for: .action(action))!], at: start)
        let found = SpringCleaning.candidates(in: g, lastUse: last, period: 30 * day, now: start.addingTimeInterval(31 * day))
        #expect(found.map(\.item.title) == ["Deploy"])
    }

    @Test func fadesOverTheSecondHalfOfThePeriod() {
        let p = 90 * day
        #expect(SpringCleaning.fade(since: start, period: p, now: start) == 0)
        #expect(SpringCleaning.fade(since: start, period: p, now: start.addingTimeInterval(45 * day)) == 0)
        #expect(abs(SpringCleaning.fade(since: start, period: p, now: start.addingTimeInterval(67.5 * day)) - 0.5) < 1e-9)
        #expect(SpringCleaning.fade(since: start, period: p, now: start.addingTimeInterval(90 * day)) == 1)
        #expect(SpringCleaning.fade(since: start, period: p, now: start.addingTimeInterval(900 * day)) == 1)
        // A clock set back doesn't fade anything.
        #expect(SpringCleaning.fade(since: start, period: p, now: start.addingTimeInterval(-900 * day)) == 0)
    }

    // MARK: The attic

    @Test func makesTheAtticAtTheEndOfTheGrid() throws {
        let a = app("A"), b = app("B"), c = app("C"), d = app("D")
        var g = Grid(rows: 1, columns: 3, pages: [
            Page(items: [.app(a), .app(b), .app(c)]),
            Page(items: [.app(d)]),
        ])
        let moved = g.moveToAttic([a.id, c.id], attic: nil, name: "Attic")
        let attic = try #require(moved)
        #expect(g.pages.map(titles) == [["B"], ["D", "Attic"]])
        #expect(g.folder(attic)?.apps.map(\.name) == ["A", "C"])
    }

    @Test func addsToTheAtticItAlreadyHas() throws {
        let a = app("A"), b = app("B"), c = app("C"), d = app("D")
        let atticFolder = Folder(name: "Old Stuff", apps: [d])
        var g = Grid(rows: 1, columns: 3, pages: [
            Page(items: [.app(a), .app(b)]),
            Page(items: [.folder(atticFolder), .app(c)]),
        ])
        let attic = g.moveToAttic([a.id, b.id, d.id], attic: atticFolder.id, name: "Attic")
        #expect(attic == atticFolder.id)
        // The page A and B left goes; D was already there.
        #expect(g.pages.map(titles) == [["Old Stuff", "C"]])
        #expect(g.folder(atticFolder.id)?.apps.map(\.name) == ["D", "A", "B"])
    }

    @Test func aMissingAtticIsMadeAgain() throws {
        let a = app("A"), b = app("B")
        var g = Grid(rows: 1, columns: 3, pages: [Page(items: [.app(a), .app(b)])])
        let moved = g.moveToAttic([a.id], attic: UUID(), name: "Attic")
        let attic = try #require(moved)
        #expect(g.pages.map(titles) == [["B", "Attic"]])
        #expect(g.folder(attic)?.apps.map(\.name) == ["A"])
    }

    @Test func takesAppsOutOfFoldersButNotFoldersThemselves() throws {
        let a = app("A"), b = app("B"), c = app("C")
        let tools = Folder(name: "Tools", apps: [a, b])
        var g = Grid(rows: 1, columns: 4, pages: [Page(items: [.folder(tools), .app(c)])])
        let moved = g.moveToAttic([a.id, tools.id], attic: nil, name: "Attic")
        let attic = try #require(moved)
        #expect(g.pages.map(titles) == [["Tools", "C", "Attic"]])
        #expect(g.folder(tools.id)?.apps.map(\.name) == ["B"])
        #expect(g.folder(attic)?.apps.map(\.name) == ["A"])
        // Nothing left to move.
        check(g.moveToAttic([tools.id], attic: attic, name: "Attic") == nil)
    }
}

/// `#expect` with a value already worked out, for calls that mutate (which the macro can't take).
private func check(_ condition: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(condition, sourceLocation: sourceLocation)
}
