import Foundation
import ServiceManagement

/// Launch-at-login registration.
///
/// This is the last thing that made the app behave worse than the launchd
/// setup it replaces — and in one respect it can behave better. The
/// LaunchAgents (`ca.nightjar.node`, `ca.nightjar.go2rtc`) are per-user agents,
/// so they start at *login*, not at boot: if the Mac mini reboots to a login
/// window and nobody signs in, no cameras record and nothing says so. For an
/// NVR that is the difference between a power cut costing you nothing and
/// costing you every recording until someone notices.
///
/// SMAppService.mainApp has the same limitation — it is still a login item —
/// so registering it is necessary but not sufficient. The real fix for the
/// unattended case is enabling automatic login on the machine itself, which is
/// a decision about physical security of that Mac, not something an app should
/// quietly arrange for you. `status` is surfaced in the menu so the situation
/// is at least visible rather than assumed.
@MainActor
enum LoginItem {
  static var isEnabled: Bool {
    SMAppService.mainApp.status == .enabled
  }

  /// Human-readable state for the menu. `.requiresApproval` is the one worth
  /// spelling out: macOS has the registration but the user has switched it off
  /// in System Settings, and no amount of re-registering overrides that.
  static var summary: String {
    switch SMAppService.mainApp.status {
    case .enabled: return "Open at Login — on"
    case .requiresApproval: return "Open at Login — needs approval in System Settings"
    case .notFound: return "Open at Login — off"
    case .notRegistered: return "Open at Login — off"
    @unknown default: return "Open at Login — unknown"
    }
  }

  /// Returns nil on success, or a message worth showing the user.
  @discardableResult
  static func setEnabled(_ enabled: Bool) -> String? {
    do {
      if enabled {
        // Registering while already enabled throws rather than being a no-op.
        guard SMAppService.mainApp.status != .enabled else { return nil }
        try SMAppService.mainApp.register()
      } else {
        try SMAppService.mainApp.unregister()
      }
      return nil
    } catch {
      return error.localizedDescription
    }
  }

  /// Opens the pane where a user can undo a `requiresApproval` state, since
  /// there is no programmatic way to clear it.
  static func openSystemSettings() {
    SMAppService.openSystemSettingsLoginItems()
  }
}
