import AppKit
import Carbon.HIToolbox
import CoreServices
import os
import ServiceManagement
import LaunchGridCore

// MARK: - Open at login

@MainActor
enum LoginItem {
    static var status: SMAppService.Status {
        #if !APP_STORE
        // For the debug scripts, which can't get a login item approved or refused.
        if ProcessInfo.processInfo.environment["LAUNCHGRID_DEBUG_LOGIN_STATUS"] == "requiresApproval" { return .requiresApproval }
        #endif
        return SMAppService.mainApp.status
    }

    /// On, or registered and waiting for the user's approval in System Settings.
    static var isRequested: Bool {
        [.enabled, .requiresApproval].contains(status)
    }

    /// Registered, but waiting for the user to allow it in System Settings.
    static var needsApproval: Bool {
        status == .requiresApproval
    }

    /// System Settings › General › Login Items, where a login item waiting for approval is allowed.
    static func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    static var statusDescription: String {
        switch status {
        case .enabled: String(localized: "Enabled")
        case .notRegistered: String(localized: "Off")
        case .requiresApproval: String(localized: "Needs approval in System Settings › General › Login Items")
        case .notFound: String(localized: "Unavailable — move LaunchGrid.app to /Applications and reopen it")
        @unknown default: String(localized: "Unknown")
        }
    }

    struct ScratchRun: LocalizedError {
        var errorDescription: String? { String(localized: "Not available in a scratch run (LAUNCHGRID_DATA_DIR is set).") }
    }

    static func set(_ on: Bool) throws {
        // A scratch build must not replace the installed copy's login item.
        guard !Preferences.isScratch else { throw ScratchRun() }
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
}
