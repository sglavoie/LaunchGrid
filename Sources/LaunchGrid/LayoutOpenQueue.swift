import AppKit
import CryptoKit
import os
import SwiftUI
import UniformTypeIdentifiers
import LaunchGridCore

extension UTType {
    static let launchGridLayout = UTType(exportedAs: "com.sglavoie.launchgrid.layout", conformingTo: .json)
}

/// Finder can send several files in one open event, including before the first scan.
/// Each load (and its confirmation or import) finishes before the next one starts.
@MainActor
final class LayoutOpenQueue {
    var pending: [URL] = []
    var ready = false
    var opening = false
    let open: (URL, @escaping @MainActor () -> Void) -> Void
    let onEmpty: () -> Void

    init(open: @escaping (URL, @escaping @MainActor () -> Void) -> Void,
         onEmpty: @escaping () -> Void) {
        self.open = open
        self.onEmpty = onEmpty
    }

    func enqueue(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pending.append(contentsOf: urls)
        advance()
    }

    func becomeReady() {
        guard !ready else { return }
        ready = true
        advance()
    }

    func advance() {
        guard ready, !opening else { return }
        guard !pending.isEmpty else { onEmpty(); return }
        opening = true
        let next = pending.removeFirst()
        open(next) { [weak self] in
            guard let self else { return }
            self.opening = false
            self.advance()
        }
    }
}
