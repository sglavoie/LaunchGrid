#if !APP_STORE
import AppKit
import Carbon
import QuickLookUI
import LaunchGridCore

/// Development aid: `LAUNCHGRID_DEBUG_SCRIPT="build;show;snap:grid;quit"` drives the UI and
/// writes PNG snapshots of our windows into `LAUNCHGRID_DEBUG_DIR` (default: the temp folder).
@MainActor
enum DebugScript {
    /// The menu the "menus" step closes once it has printed it, and the item it then chooses.
    static weak var trackedMenu: NSMenu?
    static var menuChoice: String?
    static var watchingMenus = false
    /// Where a held drag ("hold", "fhold", "panhold") is, for "release".
    static var heldAt: (point: CGPoint, window: NSWindow)?
    /// The pages `Pager` last drew, for "drawn".
    static var drawnPages: ClosedRange<Int>?
    /// The menu "menuhold" built, for "menurun".
    static var heldMenu: [MenuEntry] = []
    /// The keys the held menu's entries show, by title ("Edit Layout": "⌘E"), for scenarios.
    static var heldMenuKeys: [String: String] {
        Dictionary(heldMenu.compactMap { e in e.key.map { (e.title, $0.description) } }, uniquingKeysWith: { a, _ in a })
    }
    /// What "runagain:yes|no" answers in place of asking whether to run another copy.
    static var runAgainAnswer: Bool?
    /// What "discardeditor:yes|no" answers in place of asking to discard an editor's changes.
    static var discardEditorAnswer: Bool?
    /// What "review:keep|remove|cancel" answers in place of the grid file review sheet.
    static var reviewAnswer: NSApplication.ModalResponse?
    /// What "exportcommands:on|off" sets the save panel's "Include commands and scripts" to.
    static var includeCommandsAnswer: Bool?
    /// What "replacelayout:yes|no" answers in place of asking to replace the layout with a file.
    static var replaceAnswer: Bool?

    /// What a group of debug steps made of the step it was given.
    enum StepResult: Equatable {
        case done, unhandled, abort(String)
    }

    static func run(_ script: String, state: AppState, overlay: OverlayController, delegate: AppDelegate,
                    strict: Bool = false, completion: (@MainActor (String?) -> Void)? = nil) {
        let steps = script.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let dir = ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_DIR"] ?? NSTemporaryDirectory()
        Task {
            for step in steps {
                let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
                let arg = parts.count > 1 ? parts[1] : ""
                let results = [setupStep, windowsStep, inputStep, actionsStep, menusStep]
                var result = StepResult.unhandled
                for handler in results where result == .unhandled {
                    result = await handler(parts, arg, dir, state, overlay, delegate, strict)
                }
                switch result {
                case .done:
                    break
                case .abort(let message):
                    completion?(message)
                    return
                case .unhandled:
                    NSLog("LaunchGrid debug: unknown step \(step)")
                    if strict { completion?("Unknown debug step '\(step)'"); return }
                }
                try? await Task.sleep(for: .milliseconds(400))
            }
            completion?(nil)
        }
    }

    static func snapshot(name: String, dir: String, includingHidden: Bool = false) {
        for (i, window) in NSApp.windows.enumerated() where window.isVisible || includingHidden {
            guard let view = window.contentView, view.bounds.width > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(i).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            NSLog("LaunchGrid debug: wrote \(url.path)")
        }
    }
}
#endif
