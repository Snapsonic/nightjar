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
  private let backup = BackupService()
  private var sigtermSource: DispatchSourceSignal?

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

    // Clear leftovers from a run that did not exit cleanly, before the
    // supervisors try to bind the ports those leftovers are still holding.
    if let resources = Bundle.main.resourceURL {
      let reaped = Orphans.reap(binariesUnder: resources) { NSLog("Nightjar: %@", $0) }
      if reaped > 0 { NSLog("Nightjar: reaped %d orphaned child process(es)", reaped) }
    }

    // A plain `kill` — or anything that terminates the app without the normal
    // quit path — would otherwise orphan the children rather than stopping
    // them. SIGKILL still cannot be caught; that is what the reaper above is
    // for.
    signal(SIGTERM, SIG_IGN)
    let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    sigterm.setEventHandler { NSApp.terminate(nil) }
    sigterm.resume()
    self.sigtermSource = sigterm

    if Services.autostart {
      // go2rtc first: the node writes its config and then asks it to reload,
      // and that request simply fails if nothing is listening yet.
      go2rtc.start()
      node.start()
    }
    backup.start()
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

    // The mark itself, rather than a generic camera glyph — dimmed when
    // nothing is recording, badged when something is failing and retrying.
    statusItem?.button?.image = NightjarIcon.image(
      alpha: allRunning ? 1 : 0.35, badge: anyBackingOff)
    statusItem?.button?.toolTip =
      allRunning ? "Nightjar — recording" : anyBackingOff ? "Nightjar — restarting" : "Nightjar — stopped"

    let menu = NSMenu()
    menu.addItem(header(allRunning ? "Recording" : anyBackingOff ? "Restarting" : "Stopped"))
    for service in [go2rtc, node].compactMap({ $0 }) {
      menu.addItem(status(service))
    }
    menu.addItem(.separator())
    // Two distinct applications, so name them rather than making the user
    // discover which one "Open Nightjar" meant.
    menu.addItem(item("Open Dashboard", #selector(openDashboard)))
    menu.addItem(item("Open This Node (\(Services.port))", #selector(openUI)))
    menu.addItem(item("Reveal Logs", #selector(revealLogs)))
    menu.addItem(.separator())
    menu.addItem(header(backup.lastResult.map { "Backup — \($0)" } ?? "Backup — daily at 03:20"))
    menu.addItem(item("Back Up Config Now", #selector(backUpNow)))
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

  @objc private func openDashboard() { NSWorkspace.shared.open(Services.dashboardURL) }

  @objc private func revealLogs() {
    NSWorkspace.shared.selectFile(Paths.nodeLog.path, inFileViewerRootedAtPath: Paths.logs.path)
  }

  @objc private func backUpNow() {
    Task { await backUpNowAsync() }
  }

  private func backUpNowAsync() async {
    let result = await backup.run()
    refresh()
    // Surfaced rather than logged only: the usual reason this fails is macOS
    // refusing the app access to the Drive folder, which is invisible unless
    // somebody says so.
    if result.hasPrefix("ERROR") || result.hasPrefix("skip") {
      let alert = NSAlert()
      alert.messageText = "Backup did not complete"
      alert.informativeText =
        result + "\n\nIf this mentions permission, grant Nightjar Full Disk Access in "
        + "System Settings › Privacy & Security."
      alert.alertStyle = .warning
      alert.runModal()
    }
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
