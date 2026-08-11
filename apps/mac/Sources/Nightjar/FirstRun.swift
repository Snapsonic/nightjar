import AppKit

/// What a brand-new install says for itself.
///
/// Without this, a first launch puts a small bird in the menu bar and does
/// nothing else visible: no window, no Dock icon, no cameras, and no
/// indication that the next step is a web page on a port nobody mentioned.
/// Everything needed is reachable from the menu, but only once you know to
/// look there.
///
/// Deliberately a single alert shown once, not a wizard. The actual setup
/// happens in the node's own UI, which already exists and already knows how to
/// add a camera; duplicating that in AppKit would be a second implementation
/// to keep in step.
@MainActor
enum FirstRun {
  private static let seenKey = "firstRunShown"

  /// True the first time this runs for a given install.
  ///
  /// Keyed off having no config file rather than off the flag alone, so that
  /// someone who deletes their state and starts over is greeted again instead
  /// of being left with the silent launch this exists to prevent.
  /// Must be read before the services start: the node writes config.json
  /// within a second of launching, so asking afterwards always says "not new".
  static func capture() -> Bool {
    let hasConfig = FileManager.default.fileExists(
      atPath: Paths.config.appendingPathComponent("config.json").path)
    return !hasConfig && !UserDefaults.standard.bool(forKey: seenKey)
  }

  static func present(ifFirstLaunch wasFirstLaunch: Bool) {
    guard wasFirstLaunch else { return }
    UserDefaults.standard.set(true, forKey: seenKey)

    let alert = NSAlert()
    alert.messageText = "Nightjar is running"
    alert.informativeText = """
      Nightjar lives in the menu bar — look for the bird. It is recording \
      nothing yet, because no cameras have been added.

      Add them on this node's own page, which opens in your browser. RTSP \
      cameras need only their URL.

      Nest cameras need one extra step that Google requires and Nightjar \
      cannot do for you: your own Device Access project, which costs a \
      one-time $5 fee. The node's page walks through it.
      """
    alert.alertStyle = .informational
    alert.addButton(withTitle: "Open This Node")
    alert.addButton(withTitle: "Later")

    // The services have only just been asked to start, so the page may not be
    // answering yet. Bring the alert up regardless and let the browser retry —
    // better than a delay that makes the app look like it did nothing.
    if alert.runModal() == .alertFirstButtonReturn {
      NSWorkspace.shared.open(Services.localURL)
    }
  }
}
