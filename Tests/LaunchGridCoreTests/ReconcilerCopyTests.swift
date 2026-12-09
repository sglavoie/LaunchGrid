import Foundation
import SQLite3
import Testing
@testable import LaunchGridCore

extension ReconcilerTests {
    @Test(arguments: [false, true])
    func returningCopyKeepsItsOwnTileWhenAnotherCopyDisappears(throughAlias: Bool) {
        let first = installed("Editor", id: "com.editor", path: "/Applications/Editor.app")
        let second = installed("Editor", id: "com.editor", path: "/Users/test/Applications/Editor.app")
        let sentinel = installed("Other")
        var firstRef = first.makeRef(), secondRef = second.makeRef()
        firstRef.displayName = "Work Editor"
        secondRef.displayName = "Personal Editor"
        let folder = Folder(name: "Personal", apps: [secondRef])
        var g = Grid(pages: [Page(items: [.app(firstRef), .folder(folder), .app(sentinel.makeRef())])])
        let now = Date(timeIntervalSinceReferenceDate: 1000)
        _ = Reconciler.reconcile(&g, installed: [first, sentinel], autoAdd: false,
                                pathExists: { $0 != second.path }, now: now)
        var returned = second
        if throughAlias { returned.path = "/Applications/Linked Editor.app" }
        let report = Reconciler.reconcile(&g, installed: [returned, sentinel], autoAdd: false,
                                         pathExists: { $0 != first.path },
                                         aliases: throughAlias ? [second.path: returned.path] : [:],
                                         wasInstalledBefore: { _ in true }, now: now + 5)
        #expect(g.folder(folder.id)?.apps.map(\.id) == [secondRef.id])
        #expect(g.folder(folder.id)?.apps.map(\.title) == ["Personal Editor"])
        #expect(g.recentlyPruned.map(\.app.id) == [firstRef.id])
        #expect(report.restored == ["Personal Editor"])
        #expect(report.moved.isEmpty)
    }

    @Test func renamingAPartlyPrunedFolderSurvivesTheRestOfItsAppsUpdating() {
        let a = installed("A"), b = installed("B"), c = installed("C")
        let folder = Folder(name: "Old", apps: [a.makeRef(), b.makeRef()])
        var g = Grid(pages: [Page(items: [.folder(folder), .app(c.makeRef())])])
        _ = Reconciler.reconcile(&g, installed: [b, c], autoAdd: false, pathExists: { $0 != a.path })
        g.rename(folder.id, to: "Renamed")
        _ = Reconciler.reconcile(&g, installed: [c], autoAdd: false, pathExists: { $0 == c.path })
        #expect(g.folder(folder.id) == nil)

        _ = Reconciler.reconcile(&g, installed: [a, b, c], autoAdd: false)

        #expect(g.folder(folder.id)?.name == "Renamed")
        #expect(g.folder(folder.id)?.apps.map(\.name) == ["A", "B"])
    }

    @Test(arguments: [false, true])
    func mergingAFolderKeepsItsTemporarilyMissingApps(withExistingFolder: Bool) throws {
        let a = installed("A"), b = installed("B"), c = installed("C")
        var ref = a.makeRef()
        ref.displayName = "My A"
        let source = Folder(name: "Source", apps: [ref, b.makeRef()])
        let destination = Folder(name: "Destination", apps: [c.makeRef()])
        var g = Grid(pages: [Page(items: [.folder(source), .folder(destination)])])
        _ = Reconciler.reconcile(&g, installed: [b, c], autoAdd: false, pathExists: { $0 != a.path })

        let target: UUID
        if withExistingFolder {
            g.addToFolder([source.id], folder: destination.id)
            target = destination.id
        } else {
            let grouped = g.group([source.id, destination.id], name: "Together")
            target = try #require(grouped)
        }
        var removed = g
        removed.remove([target], installed: [b, c])
        _ = Reconciler.reconcile(&removed, installed: [a, b, c], autoAdd: true)
        #expect(removed.allApps.isEmpty, "removing the merged folder must exclude its missing apps too")

        _ = Reconciler.reconcile(&g, installed: [a, b, c], autoAdd: false)
        let expected = withExistingFolder ? ["C", "My A", "B"] : ["My A", "B", "C"]
        #expect(g.folder(target)?.apps.map(\.title) == expected)
        #expect(g.allApps.count == 3)
        #expect(g.pages.flatMap(\.items).count == 1, "the returning app belongs inside the merged folder")
        #expect(g.folder(target)?.apps.contains(where: { $0.id == ref.id }) == true)
    }

    @Test(arguments: [0, 1, 2])
    func mergedFoldersRestoreMissingAppsInOrderAtTheChosenSlot(slot: Int) {
        let all = ["A", "B", "C", "D", "E", "F", "X", "Y"].map { installed($0) }
        let first = Folder(name: "First", apps: all[0..<3].map { $0.makeRef() })
        let second = Folder(name: "Second", apps: all[3..<6].map { $0.makeRef() })
        let target = Folder(name: "Target", apps: all[6..<8].map { $0.makeRef() })
        var g = Grid(pages: [Page(items: [.folder(first), .folder(second), .folder(target)])])
        let remaining = [all[2], all[5], all[6], all[7]]
        let paths = Set(remaining.map(\.path))
        _ = Reconciler.reconcile(&g, installed: remaining, autoAdd: false, pathExists: paths.contains)
        g.addToFolder([first.id, second.id], folder: target.id, at: slot)

        // The missing apps of the second source return first; A and B return separately.
        let returning = [all[3], all[4], all[1], all[0]]
        var present = remaining
        for app in returning {
            present.append(app)
            let paths = Set(present.map(\.path))
            _ = Reconciler.reconcile(&g, installed: present, autoAdd: false, pathExists: paths.contains)
        }
        var expected = ["X", "Y"]
        expected.insert(contentsOf: ["A", "B", "C", "D", "E", "F"], at: slot)
        #expect(g.folder(target.id)?.apps.map(\.name) == expected)
        #expect(g.pages.flatMap(\.items).count == 1)
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test(arguments: [false, true])
    func removingOneCopyKeepsATemporarilyMissingCopyIncluded(throughChooser: Bool) {
        let a = installed("A"), copy = installed("A-copy", id: "com.test.a")
        let missing = a.makeRef(), kept = copy.makeRef()
        var g = Grid(pages: [Page(items: [.app(missing), .app(kept)])])
        _ = Reconciler.reconcile(&g, installed: [copy], autoAdd: false,
                                 pathExists: { $0 == copy.path })

        if throughChooser {
            Reconciler.choose(include: [], exclude: [copy], in: &g, installed: [copy])
        } else {
            g.remove([kept.id], installed: [copy])
        }
        _ = Reconciler.reconcile(&g, installed: [a, copy], autoAdd: false)

        #expect(g.allApps.map(\.id) == [missing.id])
        #expect(!g.isExcluded(a))
        #expect(g.isExcluded(copy))
    }

    @Test(arguments: [false, true])
    func removingAFolderAlsoExcludesItsTemporarilyMissingApps(autoAdd: Bool) {
        let a = installed("A"), b = installed("B")
        let copy = installed("A-copy", id: a.bundleID)
        let folder = Folder(name: "Work", apps: [a.makeRef(), b.makeRef()])
        var g = Grid(pages: [Page(items: [.folder(folder), .app(copy.makeRef())])])
        _ = Reconciler.reconcile(&g, installed: [b, copy], autoAdd: autoAdd,
                                 pathExists: { $0 != a.path })
        #expect(g.recentlyPruned.map(\.app.path) == [a.path])

        g.remove([folder.id], installed: [b, copy])
        _ = Reconciler.reconcile(&g, installed: [a, b, copy], autoAdd: autoAdd)

        #expect(g.allApps.map(\.path) == [copy.path])
        #expect(g.isExcluded(a))
        #expect(g.isExcluded(b))
        #expect(!g.isExcluded(copy), "removing a missing copy must not exclude the one kept")
        #expect(g.recentlyPruned.isEmpty)
    }

    @Test(arguments: [false, true])
    func aGoneCopyCannotTakeATileWhosePathHasAnotherSpelling(throughAlias: Bool) {
        let gone = installed("Editor", path: "/Applications/Editor.app").makeRef()
        let kept = installed("Editor", path: "/Applications/Tools/Editor.app")
        let oldPath = throughAlias ? "/Tools/Editor.app" : "/Applications/Tools/EDITOR.app"
        let ref = AppRef(bundleID: kept.bundleID, path: oldPath, name: kept.name, displayName: "Work Editor")
        let folder = Folder(name: "Work", apps: [ref])
        var g = Grid(pages: [Page(items: [.app(gone), .folder(folder)])])

        let report = Reconciler.reconcile(&g, installed: [kept], autoAdd: true,
                                          pathExists: { $0 != gone.path },
                                          aliases: throughAlias ? [oldPath: kept.path] : [:])

        #expect(g.allApps.map(\.id) == [ref.id])
        #expect(g.folder(folder.id)?.apps.first?.title == "Work Editor")
        #expect(g.allApps.first?.path == kept.path)
        #expect(report.removed == [gone.title])
        #expect(report.moved.isEmpty && report.duplicatesDropped == 0)
    }

    @Test func addingAScannedAppAlreadyOnTheGridThroughAnAliasKeepsItsTile() {
        let scanned = installed("Safari")
        let real = "/System/Cryptexes/App/System/Applications/Safari.app"
        let ref = AppRef(bundleID: scanned.bundleID, path: real, name: "Safari", displayName: "Browser")
        var g = Grid(pages: [Page(items: [.app(ref)])])

        Reconciler.add([scanned], to: &g, installed: [scanned], aliases: [real: scanned.path])

        #expect(g.allApps == [ref], "adding the same app must preserve its tile and custom name")
    }

    @Test(arguments: [false, true])
    func addingACopyClearsItsExclusionUnderAnOlderSpelling(throughAlias: Bool) {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        let oldPath = throughAlias ? "/Tools/Xcode-beta.app" : "/Applications/XCODE-BETA.app"
        var g = Grid(pages: [Page(items: [.app(original.makeRef())])], removedBundleIDs: [oldPath])

        Reconciler.add([beta], to: &g, installed: [original, beta],
                       aliases: throughAlias ? [oldPath: beta.path] : [:])
        _ = Reconciler.reconcile(&g, installed: [original, beta], autoAdd: true)

        #expect(g.removedBundleIDs.isEmpty, "a later rebuild must not exclude the app just added")
        #expect(g.allApps.map(\.path) == [original.path, beta.path])
    }

    @Test func addingDistinctScannedCopiesWhosePathsDifferOnlyInCaseKeepsBoth() {
        // A case-sensitive volume can contain both; the scanner has identified two bundles.
        let upper = installed("Editor", id: "com.test.editor")
        let lower = installed("editor", id: upper.bundleID)
        var g = Grid(pages: [Page(items: [.app(upper.makeRef())])])

        Reconciler.add([lower], to: &g, installed: [upper, lower])

        #expect(g.allApps.map(\.path) == [upper.path, lower.path])
    }

    /// Tiles are followed in visual order. A deleted Xcode-beta ahead of Xcode on the grid must
    /// not take the moved Xcode.app as "the first new copy": that copy has Xcode's file name,
    /// so it is Xcode's, and Xcode's tile follows it instead of being pruned.
    @Test func aDeletedCopyDoesNotTakeTheMovedCopyOfAnotherTile() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        let other = installed("Other")
        var g = Grid(pages: [Page(items: [.app(beta.makeRef()), .app(other.makeRef()), .app(original.makeRef())])])
        let moved = installed("Xcode", id: original.bundleID, path: "/Applications/Dev/Xcode.app")
        let scan = [other, moved]

        #expect(Reconciler.missingApps(in: g, installed: scan, pathExists: { $0 == other.path }).isEmpty)
        let report = Reconciler.reconcile(&g, installed: scan, autoAdd: true, pathExists: { $0 == other.path })

        #expect(g.allApps.map(\.path) == [other.path, moved.path])
        #expect(report.removed == ["Xcode-beta"])
        #expect(report.added.isEmpty)
    }

    @Test func addingAnExcludedCopyThroughAnotherCapitalizationClearsItsExclusion() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        var g = Grid(pages: [Page(items: [.app(original.makeRef()), .app(beta.makeRef())])])
        g.remove([g.allApps[1].id], installed: [original, beta])
        let picked = installed("XCODE-BETA", id: beta.bundleID)

        Reconciler.add([picked], to: &g, installed: [original, beta])

        #expect(!g.isExcluded(beta), "rebuilding must not remove the explicitly re-added copy")
        #expect(g.allApps.map(\.path) == [original.path, beta.path])
        #expect(g.allApps.last?.name == beta.name)
    }

    @Test(arguments: [false, true])
    func pathExclusionsFollowCaseOnlyRenames(oldSpellingExists: Bool) {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        var g = Grid(pages: [Page(items: [.app(original.makeRef()), .app(beta.makeRef())])])
        g.remove([g.allApps[1].id], installed: [original, beta])
        let renamed = installed("Xcode-Beta", id: original.bundleID)

        let report = Reconciler.reconcile(&g, installed: [original, renamed], autoAdd: true,
                                          pathExists: { _ in oldSpellingExists },
                                          wasInstalledBefore: { _ in oldSpellingExists })

        #expect(g.allApps.map(\.path) == [original.path])
        #expect(g.removedBundleIDs == [renamed.path])
        #expect(report.added.isEmpty)
        Reconciler.add([renamed], to: &g, installed: [original, renamed])
        #expect(g.removedBundleIDs.isEmpty)
        #expect(g.allApps.map(\.path) == [original.path, renamed.path])
    }

    @Test func pathExclusionsFollowScannerAliases() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID, path: "/Tools/Xcode-beta.app")
        let listed = installed("Xcode-beta", id: original.bundleID)
        var g = Grid(pages: [Page(items: [.app(original.makeRef()), .app(beta.makeRef())])])
        g.remove([g.allApps[1].id], installed: [original, beta])

        let report = Reconciler.reconcile(&g, installed: [original, listed], autoAdd: true,
                                          aliases: [beta.path: listed.path])

        #expect(g.allApps.map(\.path) == [original.path])
        #expect(g.removedBundleIDs == [listed.path])
        #expect(report.added.isEmpty)
        Reconciler.add([beta], to: &g, installed: [original, listed], aliases: [beta.path: listed.path])
        #expect(g.removedBundleIDs.isEmpty)
        #expect(g.allApps.map(\.path) == [original.path, listed.path])
    }

    @Test func pathExclusionsFollowAMovedCopy() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        var g = Grid(pages: [Page(items: [.app(original.makeRef()), .app(beta.makeRef())])])
        g.remove([g.allApps[1].id], installed: [original, beta])
        let moved = installed("Xcode-beta", id: original.bundleID, path: "/Applications/Betas/Xcode-beta.app")

        let report = Reconciler.reconcile(&g, installed: [original, moved], autoAdd: true,
                                          pathExists: { _ in false },
                                          wasInstalledBefore: { $0 != moved.path })

        #expect(g.allApps.map(\.path) == [original.path])
        #expect(g.removedBundleIDs == [moved.path])
        #expect(report.added.isEmpty)
    }

    @Test func pathExclusionsDontFollowACopyThatWasAlreadyThereOrOnTheGrid() {
        let original = installed("Xcode", id: "com.apple.dt.Xcode")
        let beta = installed("Xcode-beta", id: original.bundleID)
        let other = installed("Xcode-beta", id: original.bundleID, path: "/Applications/Betas/Xcode-beta.app")
        // Already installed before the removed copy went away: another copy, not it moved.
        var g = Grid(pages: [Page(items: [.app(original.makeRef())])], removedBundleIDs: [beta.path])
        _ = Reconciler.reconcile(&g, installed: [original, other], autoAdd: false,
                                 pathExists: { _ in false }, wasInstalledBefore: { _ in true })
        #expect(g.removedBundleIDs == [beta.path])
        // New, but with a tile of its own: the user's choice for that copy stands.
        var h = Grid(pages: [Page(items: [.app(original.makeRef()), .app(other.makeRef())])], removedBundleIDs: [beta.path])
        _ = Reconciler.reconcile(&h, installed: [original, other], autoAdd: false,
                                 pathExists: { _ in false })
        #expect(h.removedBundleIDs == [beta.path])
        #expect(h.allApps.map(\.path) == [original.path, other.path])
    }
}
