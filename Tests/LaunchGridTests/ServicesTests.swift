import AppKit
import Carbon.HIToolbox
import CoreServices
import Foundation
import os
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

@MainActor @Suite(.tempDir) struct FileAccessTests {
    @Test func aMovedItemsSettingsFollowIt() {
        let prefs = testPreferences()
        prefs.extraFolders = ["/Volumes/A/Apps", "/Users/x/Tools"]
        prefs.customImagePath = "/Users/x/Pictures/bg.jpg"
        FileAccess.migrate(prefs, from: "/Users/x/Tools", to: "/Users/x/Utilities")
        FileAccess.migrate(prefs, from: "/Users/x/Pictures/bg.jpg", to: "/Users/x/Pictures/Old/bg.jpg")
        #expect(prefs.extraFolders == ["/Volumes/A/Apps", "/Users/x/Utilities"])
        #expect(prefs.customImagePath == "/Users/x/Pictures/Old/bg.jpg")

        FileAccess.migrate(prefs, from: "/Volumes/A/Apps", to: "/Users/x/Utilities")
        #expect(prefs.extraFolders == ["/Users/x/Utilities"], "no folder twice")
    }

    @Test func onlyAppsNoLongerInUseLoseTheirBookmarks() {
        let bookmarked = ["/Users/x/Tools", "/Users/x/bg.jpg", "/Users/x/A.app", "/Users/x/B.app"]
        #expect(FileAccess.unusedApps(among: bookmarked, inUse: ["/Users/x/A.app"]) == ["/Users/x/B.app"])
    }

    @Test func appsInTheUndoHistoryAreStillInUse() throws {
        let state = makeState(["A", "B"])
        let b = try #require(state.grid.allApps.last)
        state.remove([b.id])
        #expect(state.appPathsInUse.contains(b.path), "⌘Z can bring it back")
    }

    @Test func movedAppsAreFollowedWithoutAnUndoStep() {
        let state = makeState(["A", "B"])
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        #expect(state.grid.allApps.map(\.path) == ["/Applications/A.app", "/Users/x/Apps/B.app"])
        #expect(!state.canUndo)
    }

    @Test func appsMovedDuringADragAreFollowedAtTheDrop() {
        let state = makeState(["A", "B", "C"])
        state.drag.pagerFrame = CGRect(x: 0, y: 0, width: 700, height: 500) // 100 × 100 cells
        let start = CGPoint(x: 50, y: 50)
        state.dragChanged(start: start, location: CGPoint(x: 120, y: 60))
        #expect(state.drag.active)
        let before = state.grid
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        #expect(state.grid == before, "not under the drag")

        state.cancelDrag(reopeningFolder: false)
        #expect(state.grid.allApps.map(\.path).contains("/Users/x/Apps/B.app"))
        #expect(!state.canUndo)
    }

    @Test func undoAndRedoDoNotBringBackAPlaceAMovedAppLeft() throws {
        let state = makeState(["A", "B"])
        let b = try #require(state.grid.allApps.last)
        state.apply { $0.rename(b.id, to: "Bee") }
        state.apply { $0.move([b.id], toPage: 0, at: 0) }
        state.undo()
        state.followMovedApps(["/Applications/B.app": "/Users/x/Apps/B.app"])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == ["/Applications/A.app", "/Users/x/Apps/B.app"])
        state.redo()
        state.redo()
        #expect(state.grid.allApps.map(\.path) == ["/Users/x/Apps/B.app", "/Applications/A.app"])

        state.rememberPath("/Volumes/Ext/B.app", of: b.id) // as a launch finding it elsewhere does
        state.undo()
        #expect(state.grid.allApps.last?.path == "/Volumes/Ext/B.app")
        #expect(!state.appPathsInUse.contains("/Users/x/Apps/B.app"), "its old bookmark can go")
    }

    @Test func redoingRemovalAfterACopyMovesKeepsItExcluded() throws {
        let state = makeState()
        let original = installed("Xcode")
        let beta = InstalledApp(bundleID: original.bundleID, path: "/Applications/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])
        state.undo()

        let moved = InstalledApp(bundleID: beta.bundleID, path: "/Applications/Dev/Xcode-beta.app", name: beta.name)
        state.followMovedApps([beta.path: moved.path])
        state.catalogScanned([original, moved])
        state.redo()

        #expect(state.grid.allApps.map(\.path) == [original.path], "auto-add must not undo the removal")
        #expect(state.grid.removedBundleIDs == [moved.path])
    }

    @Test func movingAScanFolderKeepsRemovedCopiesExcludedThroughUndoAndRedo() throws {
        let state = makeState()
        let original = installed("Xcode")
        let root = "/Users/x/Tools", destination = "/Users/x/Utilities"
        let beta = InstalledApp(bundleID: original.bundleID, path: root + "/Xcode-beta.app", name: "Xcode-beta")
        state.catalogScanned([original, beta])
        let tile = try #require(state.grid.allApps.first { $0.path == beta.path })
        state.remove([tile.id])

        state.followMovedApps([root: destination])
        let moved = InstalledApp(bundleID: beta.bundleID, path: destination + "/Xcode-beta.app", name: beta.name)
        state.catalogScanned([original, moved])
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])

        state.undo()
        #expect(state.grid.item(tile.id)?.app?.path == moved.path)
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [original.path])
        #expect(state.grid.removedBundleIDs == [moved.path])
    }
}

@Suite struct LauncherTests {
    @Test func onlyKnownExternalCopiesAreFallbacks() {
        let installer = "/Volumes/Xcode Installer/Xcode.app"
        let external = "/Volumes/External Apps/Xcode.app"
        #expect(Launcher.shouldRejectFallback(installer))
        #expect(!Launcher.shouldRejectFallback(external, knownPaths: [external]))
        #expect(Launcher.shouldRejectFallback(installer, knownPaths: [external]))
        #expect(!Launcher.shouldRejectFallback("/Applications/Xcode.app"))
    }

    @Test func translocatedCopiesAreNotFallbacks() throws {
        let temporary = "/private/var/folders/x/T/AppTranslocation/ABC/d/Xcode.app"
        #expect(Launcher.shouldRejectFallback(temporary))
        #expect(!Launcher.shouldRejectFallback("/Applications/Xcode.app"))

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-translocation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let translocated = dir.appendingPathComponent("AppTranslocation/ABC/d/Xcode.app")
        try FileManager.default.createDirectory(at: translocated, withIntermediateDirectories: true)
        let alias = dir.appendingPathComponent("Xcode.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: translocated)
        #expect(Launcher.shouldRejectFallback(alias.path), "a symlink must not hide a translocated copy")
    }

    @Test func copiesInTheTrashAreNotFallbacks() throws {
        #expect(Launcher.isInTrash("/Users/x/.Trash/Xcode.app"))
        #expect(Launcher.isInTrash("/Volumes/Ext/.Trashes/501/Xcode.app"))
        #expect(!Launcher.isInTrash("/Applications/Xcode.app"))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lg-trash-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let trash = dir.appendingPathComponent(".Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let app = trash.appendingPathComponent("Xcode.app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let alias = dir.appendingPathComponent("Xcode.app")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: app)
        #expect(Launcher.isInTrash(alias.path), "a symlink must not hide a Trash copy")
    }

    @Test func cancellingIsNotAnError() {
        #expect(Launcher.isUserCancel(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        let wrapped = NSError(domain: "com.apple.launchservices", code: 1,
                              userInfo: [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(userCanceledErr))])
        #expect(Launcher.isUserCancel(wrapped))
        #expect(!Launcher.isUserCancel(Launcher.NotFound()))
    }
}

@Suite struct ShortcutConflictTests {
    let cmd = UInt32(cmdKey), opt = UInt32(optionKey), shift = UInt32(shiftKey), ctrl = UInt32(controlKey)

    @Test func keypadKeysAreNamedApartFromTheMainKeys() {
        #expect(KeyCombo.keyName(kVK_ANSI_Keypad1) == "Keypad 1")
        #expect(KeyCombo.keyName(kVK_ANSI_KeypadEnter) == "Keypad ⌤")
        #expect(KeyCombo.describe(keyCode: UInt32(kVK_ANSI_Keypad5), modifiers: opt) == "⌥Keypad 5")
        #expect(KeyCombo.keyName(kVK_F5) == "F5")
    }

    @Test func commonEditingCommandsAreFlagged() {
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_C), modifiers: cmd) == "Copy (in most apps)")
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_V), modifiers: cmd) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_C), modifiers: cmd | ctrl) == nil)
    }

    @Test func optionWithAPrintableKeyBlocksTyping() {
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_E), modifiers: opt) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_2), modifiers: opt | shift) != nil)
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_Space), modifiers: opt) == nil, "the default shortcut")
        #expect(KeyCombo.conflict(keyCode: UInt32(kVK_ANSI_E), modifiers: opt | ctrl) == nil)
    }
}

@MainActor @Suite(.tempDir) struct HotkeyTests {
    @Test func aRefusedRecordedShortcutGoesBackToThePreviousOne() {
        let state = makeState()
        let prefs = state.prefs
        let previous = (keyCode: prefs.hotkeyKeyCode, modifiers: prefs.hotkeyModifiers)
        prefs.hotkeyKeyCode = UInt32(kVK_ANSI_K)
        prefs.hotkeyModifiers = UInt32(cmdKey)
        var tried: [UInt32] = []
        let ok = AppDelegate.registerHotkey(prefs: prefs, state: state, fallback: previous,
                                            register: { code, _ in tried.append(code); return code != UInt32(kVK_ANSI_K) },
                                            activeCombo: nil)
        #expect(!ok)
        #expect(tried == [UInt32(kVK_ANSI_K), previous.keyCode])
        #expect(prefs.hotkeyKeyCode == previous.keyCode && prefs.hotkeyModifiers == previous.modifiers, "the saved one works")
        #expect(state.hotkeyProblem?.contains("kept") == true)
    }

    @Test func withoutAFallbackTheRefusedShortcutStaysAndIsExplained() {
        let state = makeState()
        let prefs = state.prefs
        let code = prefs.hotkeyKeyCode
        let ok = AppDelegate.registerHotkey(prefs: prefs, state: state, fallback: nil,
                                            register: { _, _ in false }, activeCombo: nil)
        #expect(!ok)
        #expect(prefs.hotkeyKeyCode == code)
        #expect(state.hotkeyProblem?.contains("won't open LaunchGrid") == true)
    }

    @Test func anAcceptedShortcutClearsTheProblem() {
        let state = makeState()
        state.hotkeyProblem = "old"
        #expect(AppDelegate.registerHotkey(prefs: state.prefs, state: state, fallback: nil,
                                           register: { _, _ in true }, activeCombo: nil))
        #expect(state.hotkeyProblem == nil)
    }
}

@Suite struct ScratchMarkerTests {
    @Test func aMarkerBelongsToTheProcessStartItRecords() {
        let start = 1_800_000_000.123456
        let marker = AppDelegate.scratchMarkerContents(startedAt: start)
        #expect(AppDelegate.isScratchMarker(marker, startedAt: start))
        #expect(!AppDelegate.isScratchMarker(marker, startedAt: start + 60), "a reused pid's later process")
        #expect(AppDelegate.isScratchMarker("", startedAt: start), "a run that couldn't tell its start")
        #expect(AppDelegate.isScratchMarker(marker, startedAt: nil))
    }

    @Test func theKernelGivesThisProcessAStableStartTime() throws {
        let start = try #require(AppDelegate.processStart(getpid()))
        #expect(abs(start - Date().timeIntervalSince1970) < 24 * 3600)
        #expect(AppDelegate.processStart(getpid()) == start)
    }
}

@MainActor @Suite struct BackgroundTests {
    @Test func aSolidColourIsOpaqueWithReduceTransparency() {
        #expect(BackgroundView.solidOpacity(0.5, reduceTransparency: true) == 1)
        #expect(BackgroundView.solidOpacity(0, reduceTransparency: false) == 1)
        #expect(abs(BackgroundView.solidOpacity(0.5, reduceTransparency: false) - 0.6) < 1e-9)
        #expect(BackgroundView.solidOpacity(0.9, reduceTransparency: false) >= 0.15)
    }

    @Test func theGlassTakesTheBackgroundsMostVividColour() throws {
        // A mostly dark blue picture with a grey band: blue, brightened to show on the glass.
        let side = 32
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.15, blue: 0.45, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side / 3))
        let image = try #require(ctx.makeImage())
        let tint = try #require(BackgroundTint.of(image))
        #expect(tint.blue > 0.8 && tint.blue > tint.red + 0.4 && tint.blue > tint.green + 0.3)

        let grey = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        grey.setFillColor(CGColor(gray: 0.4, alpha: 1))
        grey.fill(CGRect(x: 0, y: 0, width: side, height: side))
        let greyImage = try #require(grey.makeImage())
        #expect(BackgroundTint.of(greyImage) == nil, "a grey picture leaves the glass as it is")

        #expect(BackgroundTint.of(NSColor(srgbRed: 0.12, green: 0.13, blue: 0.19, alpha: 1)) == nil, "the default solid colour is nearly grey")
        let orange = try #require(BackgroundTint.of(NSColor.systemOrange))
        #expect(orange.red > orange.blue + 0.5)
    }
}

@Suite struct BlurScaleTests {
    /// Points per working pixel, for a picture blurred by `radius` on a display `points` wide.
    func workingPixel(radius: Double, points: CGFloat, pixelScale: CGFloat, source: CGSize) -> CGFloat {
        let target = ImageBlurCache.Target(radius: radius, size: CGSize(width: points, height: points * 9 / 16), pixelScale: pixelScale)
        return ImageBlurCache.fill(source: source, target) / ImageBlurCache.workingScale(source: source, target)
    }

    @Test func aLightBlurOnALargeDisplayIsWorkedFineEnough() {
        // A 6K wallpaper on a 5K display.
        let six = CGSize(width: 6144, height: 3456)
        #expect(workingPixel(radius: 1, points: 2560, pixelScale: 2, source: six) <= 0.5 + 1e-9)
        #expect(workingPixel(radius: 3, points: 2560, pixelScale: 2, source: six) <= 1.5 + 1e-9)
        // A heavy blur still works at the reduced size.
        #expect(abs(ImageBlurCache.workingScale(source: six, .init(radius: 30, size: CGSize(width: 2560, height: 1440), pixelScale: 2)) - 1600.0 / 6144) < 1e-9)
    }

    @Test func noBlurIsNeverFinerThanTheScreen() {
        let target = ImageBlurCache.Target(radius: 0, size: CGSize(width: 1512, height: 982), pixelScale: 2)
        #expect(ImageBlurCache.workingScale(source: CGSize(width: 6144, height: 3456), target) <= 1)
        #expect(abs(ImageBlurCache.workingScale(source: CGSize(width: 6144, height: 3456), target) - 982.0 / 3456 * 2) < 1e-9, "filled by its height")
    }
}

@Suite(.tempDir) struct BlurCacheIdentityTests {
    @Test func aPictureChangedAnywhereInPlaceIsANewPicture() throws {
        try FileManager.default.createDirectory(at: TempDir.url, withIntermediateDirectories: true)
        let url = TempDir.url.appendingPathComponent("bg.jpg")
        try Data(repeating: 1, count: 200_000).write(to: url)
        let first = ImageBlurCache.identity(of: url)
        #expect(ImageBlurCache.identity(of: url) == first, "the same file reads the same")

        // Written into the same file, as `cp` does: the same inode and the same size.
        func overwrite(at offset: UInt64) throws {
            let handle = try FileHandle(forWritingTo: url)
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: Data([2]))
            try handle.close()
        }
        try overwrite(at: 100_000)
        let second = ImageBlurCache.identity(of: url)
        #expect(second != first, "a change between the first and last 64 KB")
        try overwrite(at: 199_999)
        let third = ImageBlurCache.identity(of: url)
        #expect(third != second, "a change at the end")
        try overwrite(at: 0)
        #expect(ImageBlurCache.identity(of: url) != third, "a change at the start")
    }
}

@MainActor @Suite(.tempDir) struct DragDeferralTests {
    @Test func aDeferredRefreshDoesNotMakeAnExistingCopyLookNew() throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = false
        let a = try #require(state.grid.allApps.first)
        let copy = InstalledApp(bundleID: a.bundleID, path: "/Applications/Other A.app", name: "Other A")
        state.catalogScanned([installed("A"), installed("B"), copy])

        state.drag.active = true
        state.reconcile() // e.g. a background read finishes before the next scan
        state.catalogScanned([installed("B"), copy])
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.name) == ["B"], "the missing app must not become its existing copy")
    }

    @Test(arguments: [false, true])
    func repeatedScansDuringADragPreserveARenamedAppsTile(autoAdd: Bool) throws {
        let state = makeState(["A", "B"])
        state.prefs.autoAddApps = autoAdd
        state.catalogScanned([installed("A"), installed("B")])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        let renamed = InstalledApp(bundleID: a.bundleID, path: "/Applications/New A.app", name: "New A")

        state.drag.active = true
        state.catalogScanned([renamed, installed("B")])
        state.catalogScanned([renamed, installed("B")])
        #expect(state.grid.allApps.first?.path == a.path)
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.path) == [renamed.path, installed("B").path])
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.title == "Custom")
        state.undo()
        #expect(state.grid.allApps.first?.id == a.id)
        #expect(state.grid.allApps.first?.path == renamed.path)
    }

    @Test func consecutiveMovesDuringADragReachTheFinalPath() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.drag.active = true
        state.followMovedApps([a.path: "/Applications/Middle.app"])
        state.followMovedApps(["/Applications/Middle.app": "/Applications/Final.app"])
        #expect(state.grid.allApps.first?.path == a.path)
        state.cancelDrag()

        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
        state.undo()
        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
        state.redo()
        #expect(state.grid.allApps.first?.path == "/Applications/Final.app")
    }

    /// The bookmark of an app that moved mid-drag is filed under its new path at once, while
    /// the grid follows at the drop: a save in between must count the new path as in use.
    @Test func whereAnAppMovedMidDragIsInUseBeforeTheDrop() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        state.drag.active = true
        state.followMovedApps([a.path: "/Applications/Middle.app"])
        state.followMovedApps(["/Applications/Middle.app": "/Applications/Final.app"])
        #expect(state.appPathsInUse.contains("/Applications/Final.app"))
        #expect(state.pathsInUse.contains("/Applications/Final.app"))
        state.cancelDrag()
        #expect(state.appPathsInUse.contains("/Applications/Final.app"))
        #expect(!state.appPathsInUse.contains("/Applications/Middle.app"))
    }

    @Test func swappingPathsDuringADragUpdatesHistoryOnlyOnce() throws {
        let state = makeState(["A", "B"])
        let a = try #require(state.grid.allApps.first)
        let b = try #require(state.grid.allApps.last)
        state.apply { $0.rename(a.id, to: "Custom") }
        state.drag.active = true
        state.followMovedApps([a.path: b.path, b.path: a.path])
        state.cancelDrag()

        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
        state.undo()
        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
        state.redo()
        #expect(state.grid.allApps.map(\.path) == [b.path, a.path])
    }

    @Test func aScanDuringADragWaitsForTheDrop() {
        let state = makeState(["A"])
        state.catalogScanned([installed("A")])
        state.drag.active = true
        state.catalogScanned(["A", "B"].map(installed))
        #expect(state.grid.allApps.map(\.name) == ["A"], "the drag's slots stay as they are")
        state.cancelDrag()
        #expect(state.grid.allApps.map(\.name) == ["A", "B"])
    }

    @Test func escapeDuringADragOutOfAFolderReopensIt() throws {
        let state = makeState(["A", "B", "C"])
        let ids = state.grid.pages[0].items.map(\.id)
        state.apply { _ = $0.group(Array(ids.prefix(2)), name: "F") }
        let folder = try #require(state.grid.pages[0].items.compactMap(\.folder).first)
        state.openFolder(folder.id)
        state.drag.active = true
        state.drag.source = .folder(folder.id)
        state.closeFolder() // as dragging out of it does
        state.cancelDrag()
        #expect(state.openFolderID == folder.id)

        state.drag.active = true
        state.drag.source = .folder(folder.id)
        state.closeFolder()
        state.didHide()
        #expect(state.openFolderID == nil, "hiding closes it")
    }

    @Test func aSearchEndedAnotherWayForgetsTheFolderItStartedIn() throws {
        let state = makeState(["A", "B", "C"])
        let ids = state.grid.pages[0].items.map(\.id)
        state.apply { _ = $0.group(Array(ids.prefix(2)), name: "F") }
        let folder = try #require(state.grid.pages[0].items.compactMap(\.folder).first)
        state.openFolder(folder.id)
        state.folderBeforeSearch = (folder.id, 0) // as typing does
        state.openFolderID = nil
        state.query = "c"
        state.didHide()
        state.endSearch()
        #expect(state.openFolderID == nil, "a later ⌘F or Esc doesn't reopen it")

        state.openFolder(folder.id)
        state.folderBeforeSearch = (folder.id, 0)
        state.openFolderID = nil
        state.query = "c"
        state.endSearch()
        #expect(state.openFolderID == folder.id, "ending the search itself still goes back")
    }

    @Test func swipingPastTheFirstOrLastPageGivesWayLittle() {
        let state = makeState(["A"])
        state.apply { _ = $0.addPage() }
        #expect(state.swipeOffset(for: -300, width: 1000) == -300, "towards the next page")
        let pastFirst = state.swipeOffset(for: 300, width: 1000)
        #expect(pastFirst > 0 && pastFirst < 200)
        #expect(state.swipeOffset(for: 3000, width: 1000) < 200, "never past a fifth of the page")
        #expect(state.swipeOffset(for: 900, width: 1000) > pastFirst, "further still gives a little more")
        state.goToPage(1)
        #expect(state.swipeOffset(for: 300, width: 1000) == 300)
        #expect(state.swipeOffset(for: -300, width: 1000) == -pastFirst)
        #expect(state.swipeOffset(for: 900, width: 1000) == 600, "at most 0.6 of a page")
    }
}
