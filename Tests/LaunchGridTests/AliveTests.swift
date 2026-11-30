import Foundation
import Testing
@testable import LaunchGrid
@testable import LaunchGridCore

/// Folders sized to their apps, Dock badges on folders and the kinds of document an app opens.
@MainActor @Suite(.tempDir) struct AliveTests {
    @Test func aFolderShowsAsManyColumnsAsItsAppsUpToTheGrids() {
        let grid = Grid(rows: 5, columns: 7)
        #expect(FolderLayout.columns(apps: 1, grid: grid) == 1)
        #expect(FolderLayout.columns(apps: 3, grid: grid) == 3)
        #expect(FolderLayout.columns(apps: 7, grid: grid) == 7)
        #expect(FolderLayout.columns(apps: 30, grid: grid) == 7)
        #expect(FolderLayout.columns(apps: 0, grid: grid) == 1)
        // Pages are still counted in full rows of the grid.
        #expect(FolderLayout.perPage(grid) == 28)
    }

    @Test func aFolderAddsUpItsAppsNumbersOrShowsADot() {
        #expect(DockBadges.folderLabel([]) == nil)
        #expect(DockBadges.folderLabel(["3", "12"]) == "15")
        #expect(DockBadges.folderLabel(["3", "•"]) == "•")
    }

    @Test func broadKindsSayNothingAboutAnApp() throws {
        let app = TempDir.url.appendingPathComponent("Viewer.app/Contents")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleIdentifier": "test.viewer",
            "CFBundleDocumentTypes": [
                ["CFBundleTypeRole": "Viewer", "LSItemContentTypes": ["public.plain-text", "public.data"]],
                ["CFBundleTypeRole": "None", "LSItemContentTypes": ["public.rtf"]],
                ["CFBundleTypeRole": "Editor", "CFBundleTypeExtensions": ["pdf"]],
            ],
        ]
        try (info as NSDictionary).write(to: app.appendingPathComponent("Info.plist"))
        let types = RecentDocuments.documentTypes(appPath: app.deletingLastPathComponent().path)
        #expect(types == ["public.plain-text", "com.adobe.pdf"])
    }
}
