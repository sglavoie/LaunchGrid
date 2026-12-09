import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - Global hotkey

/// A single global hotkey through Carbon's `RegisterEventHotKey` (no Accessibility permission needed).
@MainActor
final class HotkeyService {
    static let shared = HotkeyService()

    var onTrigger: () -> Void = {}
    var hotKey: EventHotKeyRef?
    var handler: EventHandlerRef?
    /// The combo `hotKey` is registered for.
    private(set) var activeCombo: (keyCode: UInt32, modifiers: UInt32)?

    /// Registers the combo in place of the current one. The old one is released only once the
    /// new one is in, so a failure leaves the previous shortcut working.
    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> Bool {
        if hotKey != nil, let active = activeCombo, active.keyCode == keyCode, active.modifiers == modifiers { return true }
        guard installHandlerIfNeeded() else { return false }
        let id = EventHotKeyID(signature: OSType(0x4C47_5244), id: 1) // 'LGRD'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            NSLog("LaunchGrid: hotkey registration failed (\(status))")
            return false
        }
        unregister()
        hotKey = ref
        activeCombo = (keyCode, modifiers)
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        activeCombo = nil
    }

    /// False when the handler couldn't be installed: a registered hotkey would never fire.
    func installHandlerIfNeeded() -> Bool {
        guard handler == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            // Carbon delivers hotkey events on the main thread.
            MainActor.assumeIsolated { HotkeyService.shared.onTrigger() }
            return noErr
        }, 1, &spec, nil, &handler)
        guard status == noErr else {
            NSLog("LaunchGrid: installing the hotkey handler failed (\(status))")
            handler = nil
            return false
        }
        return true
    }
}

enum KeyCombo {
    static func carbonModifiers(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= UInt32(cmdKey) }
        if flags.contains(.option) { m |= UInt32(optionKey) }
        if flags.contains(.control) { m |= UInt32(controlKey) }
        if flags.contains(.shift) { m |= UInt32(shiftKey) }
        return m
    }

    static func describe(keyCode: UInt32, modifiers: UInt32) -> String {
        var s = ""
        if modifiers & UInt32(controlKey) != 0 { s += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { s += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { s += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { s += "⌘" }
        return s + keyName(Int(keyCode))
    }

    static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// Keypad keys, which would otherwise read the same as the main keys they copy.
    static let keypadKeys: [Int: String] = [
        kVK_ANSI_Keypad0: "0", kVK_ANSI_Keypad1: "1", kVK_ANSI_Keypad2: "2", kVK_ANSI_Keypad3: "3",
        kVK_ANSI_Keypad4: "4", kVK_ANSI_Keypad5: "5", kVK_ANSI_Keypad6: "6", kVK_ANSI_Keypad7: "7",
        kVK_ANSI_Keypad8: "8", kVK_ANSI_Keypad9: "9", kVK_ANSI_KeypadDecimal: ".", kVK_ANSI_KeypadPlus: "+",
        kVK_ANSI_KeypadMinus: "-", kVK_ANSI_KeypadMultiply: "*", kVK_ANSI_KeypadDivide: "/",
        kVK_ANSI_KeypadEquals: "=", kVK_ANSI_KeypadClear: "⌧", kVK_ANSI_KeypadEnter: "⌤",
    ]

    static func keyName(_ code: Int) -> String {
        if let f = functionKeys[code] { return f }
        if let k = keypadKeys[code] { return String(localized: "Keypad \(k)") }
        switch code {
        case kVK_Space: return String(localized: "Space")
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        default: return characterName(code) ?? String(localized: "Key \(code)")
        }
    }

    /// The character the key produces on the current keyboard layout.
    static func characterName(_ code: Int) -> String? {
        guard let keyCode = UInt16(exactly: code),
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4)
        var length = 0
        let status = data.withUnsafeBytes { raw -> OSStatus in
            guard let layout = raw.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return -1 }
            return UCKeyTranslate(layout, keyCode, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                  OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: chars, count: length).uppercased()
    }

    /// Whether `conflict` names a macOS shortcut that can be turned off in System Settings.
    static func conflictIsSystemSetting(keyCode: UInt32, modifiers: UInt32) -> Bool {
        knownShortcuts.contains { $0.0 == Int(keyCode) && $0.1 == modifiers && $0.3 != nil }
    }

    /// Whether `conflict` can tell a system shortcut turned off in System Settings from one
    /// still on. Not in the sandbox, where the system's shortcut settings can't be read (nor in
    /// the Mac App Store build, which doesn't try): such a conflict may already be resolved.
    static var readsSystemShortcuts: Bool {
        #if APP_STORE
        false
        #else
        !Sandbox.isActive
        #endif
    }

    /// Known system shortcuts. No public API lists them, so this is a static best effort.
    /// Entries with a symbolic hotkey ID are skipped when the user has turned that shortcut off
    /// or moved it to another key in System Settings.
    static var knownShortcuts: [(Int, UInt32, String, Int?)] {
        let cmd = UInt32(cmdKey), opt = UInt32(optionKey), ctrl = UInt32(controlKey), shift = UInt32(shiftKey)
        return [
            (kVK_Space, cmd, String(localized: "Spotlight"), 64),
            (kVK_Space, cmd | opt, String(localized: "Finder search window"), 65),
            (kVK_Space, ctrl, String(localized: "Select previous input source"), 60),
            (kVK_Space, ctrl | opt, String(localized: "Select next input source"), 61),
            (kVK_Space, ctrl | cmd, String(localized: "Character Viewer"), nil),
            (kVK_Tab, cmd, String(localized: "App Switcher"), nil),
            (kVK_ANSI_3, cmd | shift, String(localized: "Screenshot"), 28),
            (kVK_ANSI_4, cmd | shift, String(localized: "Screenshot selection"), 30),
            (kVK_ANSI_5, cmd | shift, String(localized: "Screenshot toolbar"), 184),
            (kVK_ANSI_Q, cmd | ctrl, String(localized: "Lock Screen"), nil),
            (kVK_UpArrow, ctrl, String(localized: "Mission Control"), 32),
            (kVK_DownArrow, ctrl, String(localized: "Application windows"), 33),
            (kVK_F3, 0, String(localized: "Mission Control"), nil),
            (kVK_F11, 0, String(localized: "Show Desktop"), 36),
            (kVK_ANSI_Q, cmd, String(localized: "Quit (in every app)"), nil),
            (kVK_ANSI_W, cmd, String(localized: "Close Window (in every app)"), nil),
        ]
    }

    static func conflict(keyCode: UInt32, modifiers: UInt32) -> String? {
        let cmd = UInt32(cmdKey), opt = UInt32(optionKey), shift = UInt32(shiftKey)
        if let match = knownShortcuts.first(where: { $0.0 == Int(keyCode) && $0.1 == modifiers }) {
            if let id = match.3, !isSystemShortcutActive(id: id, keyCode: keyCode, modifiers: modifiers) { return nil }
            return match.2
        }
        // A global shortcut takes the key from every app, so these stop working everywhere.
        if modifiers == cmd, let command = commonCommands[Int(keyCode)] { return String(localized: "\(command) (in most apps)") }
        if modifiers == opt || modifiers == opt | shift, printableKeys.contains(Int(keyCode)) {
            return String(localized: "typing special characters (⌥ with this key types an accent or symbol)")
        }
        return nil
    }

    /// ⌘ shortcuts that nearly every app uses for editing and documents.
    static let commonCommands: [Int: String] = [
        kVK_ANSI_A: String(localized: "Select All"), kVK_ANSI_C: String(localized: "Copy"), kVK_ANSI_V: String(localized: "Paste"), kVK_ANSI_X: String(localized: "Cut"),
        kVK_ANSI_Z: String(localized: "Undo"), kVK_ANSI_S: String(localized: "Save"), kVK_ANSI_F: String(localized: "Find"), kVK_ANSI_G: String(localized: "Find Next"),
        kVK_ANSI_P: String(localized: "Print"), kVK_ANSI_N: String(localized: "New"), kVK_ANSI_T: String(localized: "New Tab"), kVK_ANSI_O: String(localized: "Open"),
        kVK_ANSI_H: String(localized: "Hide"), kVK_ANSI_M: String(localized: "Minimize"), kVK_ANSI_B: String(localized: "Bold"), kVK_ANSI_I: String(localized: "Italic"),
        kVK_ANSI_U: String(localized: "Underline"), kVK_ANSI_R: String(localized: "Reload"), kVK_ANSI_L: String(localized: "Go to Address"),
        kVK_ANSI_Comma: String(localized: "Settings"), kVK_ANSI_Grave: String(localized: "Cycle Windows"),
    ]

    /// Keys that type a character: with ⌥ (or ⌥⇧) alone they type accents and symbols. Space
    /// isn't one of them, so the default ⌥Space stays quiet.
    static let printableKeys: Set<Int> = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H,
        kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P,
        kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z,
        kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7,
        kVK_ANSI_8, kVK_ANSI_9,
        kVK_ANSI_Minus, kVK_ANSI_Equal, kVK_ANSI_LeftBracket, kVK_ANSI_RightBracket, kVK_ANSI_Backslash,
        kVK_ANSI_Semicolon, kVK_ANSI_Quote, kVK_ANSI_Comma, kVK_ANSI_Period, kVK_ANSI_Slash, kVK_ANSI_Grave,
        kVK_ISO_Section,
    ]

    /// Whether macOS still binds symbolic hotkey `id` to this combo. A missing entry means the
    /// default binding, which is on.
    static func isSystemShortcutActive(id: Int, keyCode: UInt32, modifiers: UInt32) -> Bool {
        #if APP_STORE
        return true
        #else
        guard readsSystemShortcuts, let all = UserDefaults(suiteName: "com.apple.symbolichotkeys")?
                .dictionary(forKey: "AppleSymbolicHotKeys"),
              let entry = all[String(id)] as? [String: Any] else { return true }
        if let enabled = entry["enabled"] as? Bool, !enabled { return false }
        // parameters are [character, key code, NSEvent modifier flags].
        guard let params = (entry["value"] as? [String: Any])?["parameters"] as? [Int], params.count == 3 else { return true }
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        let stored = NSEvent.ModifierFlags(rawValue: UInt(params[2])).intersection([.command, .option, .control, .shift])
        return params[1] == Int(keyCode) && stored == flags
        #endif
    }
}
