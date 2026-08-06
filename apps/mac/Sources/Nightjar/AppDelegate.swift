import AppKit
import ServiceManagement

/// Menu bar interface: what is running, and the few things worth doing to it.
///
/// The status item is the whole point of the app. Today's answer to "is the
/// NVR up?" is `launchctl list | grep nightjar` and reading a log, which is
/// why a camera can stop recording for hours without anyone noticing.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
  private var statusItem: NSStatusItem?
  private var go2rtc: Supervisor?
  private var node: Supervisor?

  func applicationDidFinishLaunching(_ notification: Notification) {
    do {
      try Paths.ensureDirectories()
    } catch {
      presentFatal("Could not create \(Paths.support.path): \(error.localizedDescription)")
      return
    }

    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

    guard let go2rtc = Services.makeGo2rtc(), let node = Services.makeNode() else {
      presentFatal("This build is missing its bundled binaries — rebuild with scripts/build.sh.")
      return
    }
    self.go2rtc = go2rtc
    self.node = node

    for service in [go2rtc, node] {
      service.onStateChange = { [weak self] _ in self?.refresh() }
    }

    if Services.autostart {
      // go2rtc first: the node writes its config and then asks it to reload,
      // and that request simply fails if nothing is listening yet.
      go2rtc.start()
      node.start()
    }
    refresh()
  }

  /// Stop the children before the app goes away. Without this they are
  /// reparented to launchd and keep running, holding the port and the camera
  /// streams — so the next launch fails in a way that looks unrelated.
  func applicationWillTerminate(_ notification: Notification) {
    node?.stop()
    go2rtc?.stop()
    // terminate() is asynchronous; give the node its moment to save scenery
    // and close open segments rather than losing them on every quit.
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, node?.state != .stopped {
      RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
  }

  // MARK: - Menu

  private func refresh() {
    let states = [go2rtc?.state, node?.state].compactMap { $0 }
    let allRunning = !states.isEmpty && states.allSatisfy { if case .running = $0 { return true } else { return false } }
    let anyBackingOff = states.contains { if case .backingOff = $0 { return true } else { return false } }

    let symbol: String =
      anyBackingOff ? "exclamationmark.triangle.fill" : (allRunning ? "video.fill" : "video.slash.fill")
    statusItem?.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Nightjar")

    let menu = NSMenu()
    menu.addItem(header(allRunning ? "Recording" : anyBackingOff ? "Restarting" : "Stopped"))
    for service in [go2rtc, node].compactMap({ $0 }) {
      menu.addItem(status(service))
    }
    menu.addItem(.separator())
    menu.addItem(item("Open Nightjar", #selector(openUI)))
    menu.addItem(item("Reveal Logs", #selector(revealLogs)))
    menu.addItem(.separator())
    let login = item(LoginItem.summary, #selector(toggleLoginItem))
    login.state = LoginItem.isEnabled ? .on : .off
    menu.addItem(login)
    menu.addItem(item(allRunning || anyBackingOff ? "Stop" : "Start",
                      allRunning || anyBackingOff ? #selector(stopAll) : #selector(startAll)))
    menu.addItem(item("Quit Nightjar", #selector(NSApplication.terminate(_:)), key: "q"))
    statusItem?.menu = menu
  }

  private func status(_ service: Supervisor) -> NSMenuItem {
    let detail: String
    switch service.state {
    case .stopped:
      detail = "stopped"
    case .running(let pid, let since):
      detail = "running · \(Self.duration.string(from: Date().timeIntervalSince(since)) ?? "") · pid \(pid)"
    case .backingOff(let until, let lastExit):
      let wait = max(0, Int(until.timeIntervalSinceNow.rounded()))
      detail = "exited (\(lastExit)) · retrying in \(wait)s"
    }
    return header("\(service.name) — \(detail)")
  }

  private static let duration: DateComponentsFormatter = {
    let f = DateComponentsFormatter()
    f.allowedUnits = [.day, .hour, .minute]
    f.unitsStyle = .abbreviated
    f.maximumUnitCount = 2
    return f
  }()

  private func header(_ title: String) -> NSMenuItem {
    let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    item.isEnabled = false
    return item
  }

  private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
    let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
    item.target = self
    return item
  }

  // MARK: - Actions

  @objc private func openUI() { NSWorkspace.shared.open(Services.localURL) }

  @objc private func revealLogs() {
    NSWorkspace.shared.selectFile(Paths.nodeLog.path, inFileViewerRootedAtPath: Paths.logs.path)
  }

  @objc private func toggleLoginItem() {
    // requiresApproval cannot be cleared programmatically — the switch lives in
    // System Settings and only the user can flip it, so send them there rather
    // than silently doing nothing.
    if SMAppService.mainApp.status == .requiresApproval {
      LoginItem.openSystemSettings()
      return
    }
    if let problem = LoginItem.setEnabled(!LoginItem.isEnabled) {
      let alert = NSAlert()
      alert.messageText = "Could not change Open at Login"
      alert.informativeText = problem
      alert.runModal()
    }
    refresh()
  }

  @objc private func startAll() {
    go2rtc?.start()
    node?.start()
  }

  @objc private func stopAll() {
    node?.stop()
    go2rtc?.stop()
  }

  private func presentFatal(_ message: String) {
    let alert = NSAlert()
    alert.messageText = "Nightjar cannot start"
    alert.informativeText = message
    alert.alertStyle = .critical
    alert.runModal()
    NSApp.terminate(nil)
  }
}
