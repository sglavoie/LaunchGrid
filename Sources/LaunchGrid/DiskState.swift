import AppKit
import Observation
import SwiftUI
import LaunchGridCore

/// Inline text editing requested by the UI (rename, page title).
/// What a scan saw of the disk besides the apps, read with it.
struct DiskState: Equatable, Sendable {
    /// Scan folders that didn't exist.
    var missingRoots: [String] = []
    /// Of the folders the scan couldn't list, those that exist.
    var unreadable: [String] = []
    /// Names of mounted volumes; nil until read.
    var mountedVolumes: Set<String>?

    nonisolated static func read(roots: [String], unlisted: [String]) -> DiskState {
        let fm = FileManager.default
        return DiskState(missingRoots: roots.filter { !fm.fileExists(atPath: $0) },
                         unreadable: unlisted.filter { fm.fileExists(atPath: $0) },
                         mountedVolumes: Volume.mountedNames())
    }
}

struct TextEditRequest: Identifiable {
    /// By ID, not index: a rescan can remove pages while the edit is open.
    enum Target { case item(UUID), pageTitle(UUID) }
    let id = UUID()
    var target: Target
    var title: String
    var text: String

    var isPageTitle: Bool {
        if case .pageTitle = target { true } else { false }
    }
}
