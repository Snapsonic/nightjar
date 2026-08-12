import AppKit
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
/// `SMAppService` has the same limitation — it is still a login item — so
/// registering it is necessary but not sufficient. The real fix for the
/// unattended case is enabling automatic login on the machine itself, which is
/// a decision about physical security of that Mac, not something an app should
/// quietly arrange for you. `summary` is surfaced in the menu so the situation
/// is at least visible rather than assumed.
///
/// On macOS 12 `SMAppService` does not exist, so the app writes a LaunchAgent
/// instead — see `LegacyLoginItem`. That is the mechanism this app was built to
/// replace, which is worth being uncomfortable about; the difference is that
/// here it launches the app, which then supervises its own children, rather
/// than launchd owning the services directly.
@MainActor
enum LoginItem {
  static var isEnabled: Bool {
    if #available(macOS 13.0, *) {
      return SMAppService.mainApp.status == .enabled
    }
    return LegacyLoginItem.isEnabled
  }

  /// Human-readable state for the menu. `.requiresApproval` is the one worth
  /// spelling out: macOS has the registration but the user has switched it off
  /// in System Settings, and no amount of re-registering overrides that.
  static var summary: String {
    if #available(macOS 13.0, *) {
      switch SMAppService.mainApp.status {
      case .enabled: return "Open at Login — on"
      case .requiresApproval: return "Open at Login — needs approval in System Settings"
      case .notFound, .notRegistered: return "Open at Login — off"
      @unknown default: return "Open at Login — unknown"
      }
    }
    return LegacyLoginItem.isEnabled ? "Open at Login — on" : "Open at Login — off"
  }

  /// True when the user must go to System Settings themselves — there is no
  /// programmatic way to clear an approval the user revoked.
  static var needsApproval: Bool {
    if #available(macOS 13.0, *) {
      return SMAppService.mainApp.status == .requiresApproval
    }
    return false
  }

  /// Returns nil on success, or a message worth showing the user.
  @discardableResult
  static func setEnabled(_ enabled: Bool) -> String? {
    if #available(macOS 13.0, *) {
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
    return LegacyLoginItem.setEnabled(enabled)
  }

  /// Opens the pane where a user can undo a `requiresApproval` state.
  static func openSystemSettings() {
    if #available(macOS 13.0, *) {
      SMAppService.openSystemSettingsLoginItems()
    } else {
      // Monterey has no Login Items pane in System Settings; the equivalent
      // lives in System Preferences → Users & Groups.
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preferences.users?LoginItemsPref") {
        NSWorkspace.shared.open(url)
      }
    }
  }
}

/// Launch-at-login on macOS 12, where `SMAppService` does not exist.
///
/// Writes a LaunchAgent that starts the app itself. `SMLoginItemSetEnabled`
/// is the other option and is worse here: it needs a separate helper target
/// inside the bundle, and it is deprecated in exactly the releases we would be
/// adopting it for.
///
/// The plist points at the installed bundle's real path rather than a fixed
/// /Applications location, so an app run from anywhere still registers
/// correctly — and a stale agent pointing at a deleted copy is detected and
/// rewritten rather than silently failing at every login.
@MainActor
enum LegacyLoginItem {
  private static let label = "ca.nightjar.app.login"

  private static var plistURL: URL {
    FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/LaunchAgents/\(label).plist")
  }

  private static var executable: String {
    Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Nightjar").path
  }

  static var isEnabled: Bool {
    guard let data = try? Data(contentsOf: plistURL),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let args = plist["ProgramArguments"] as? [String], let path = args.first
    else { return false }
    // An agent pointing at a bundle that has moved or been deleted is not
    // "enabled" in any useful sense.
    return path == executable && FileManager.default.fileExists(atPath: path)
  }

  @discardableResult
  static func setEnabled(_ enabled: Bool) -> String? {
    let fm = FileManager.default
    do {
      if enabled {
        let plist: [String: Any] = [
          "Label": label,
          "ProgramArguments": [executable],
          "RunAtLoad": true,
          // Not KeepAlive: the app supervises its own children, and relaunching
          // it after a deliberate Quit would make the menu's Quit meaningless.
          "KeepAlive": false,
        ]
        try fm.createDirectory(
          at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
          fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
      } else if fm.fileExists(atPath: plistURL.path) {
        try fm.removeItem(at: plistURL)
      }
      return nil
    } catch {
      return error.localizedDescription
    }
  }
}
