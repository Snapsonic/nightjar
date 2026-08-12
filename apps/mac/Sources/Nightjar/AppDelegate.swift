import AppKit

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
  private let status = NodeStatus()
  private let updater = Updater()
  private var sigtermSource: DispatchSourceSignal?

  func applicationDidFinishLaunching(_ notification: Notification) {
    // Decided before anything starts: the node writes config.json within a
    // second, and this is keyed off that file not existing yet.
    let wasFirstLaunch = FirstRun.capture()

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
    // Stop the services before Sparkle swaps the bundle out from under them.
    updater.willRelaunch = { [weak self] in
      self?.node?.stop()
      self?.go2rtc?.stop()
    }
    updater.start()

    backup.start()
    status.onChange = { [weak self] in self?.refresh() }
    status.start()
    refresh()

    // After the menu bar exists, so the alert points at something the user can
    // already see.
    FirstRun.present(ifFirstLaunch: wasFirstLaunch)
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

    // A stale camera badges the icon exactly like a crashing service, because
    // to the person who needs to know, they are the same problem: something is
    // not being recorded. Processes running is not the claim worth making.
    let stale = status.stale
    let badge = anyBackingOff || !stale.isEmpty
    statusItem?.button?.image = NightjarIcon.image(alpha: allRunning ? 1 : 0.35, badge: badge)

    let summary: String
    if !allRunning {
      summary = anyBackingOff ? "Restarting" : "Stopped"
    } else if stale.isEmpty {
      summary = status.reachable
        ? "Recording · \(status.cameras.filter { $0.enabled && $0.record }.count) cameras"
        : "Recording"
    } else {
      summary = stale.count == 1
        ? "1 camera not recording" : "\(stale.count) cameras not recording"
    }
    statusItem?.button?.toolTip = "Nightjar — \(summary)"

    let menu = NSMenu()
    menu.addItem(header(summary))

    // Cameras first: they are the reason the app exists, and the services
    // below are only interesting when a camera is not working.
    if status.reachable && !status.cameras.isEmpty {
      menu.addItem(.separator())
      for camera in status.cameras.sorted(by: { ($0.staleness ?? -1) > ($1.staleness ?? -1) }) {
        menu.addItem(cameraItem(camera))
      }
    }

    menu.addItem(.separator())
    for service in [go2rtc, node].compactMap({ $0 }) {
      menu.addItem(status(service))
    }
    menu.addItem(.separator())
    // Two distinct applications, so name them rather than making the user
    // discover which one "Open Nightjar" meant.
    menu.addItem(item("Open Dashboard", #selector(openDashboard)))
    menu.addItem(item("Open This Node (\(Services.port))", #selector(openUI)))
    menu.addItem(item("Reveal Logs", #selector(revealLogs)))
    menu.addItem(item("Check for Updates…", #selector(checkForUpdates)))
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

  /// One camera, and how long since it last recorded.
  ///
  /// The duration is the point. "Nest Cam — offline" is what the old boolean
  /// could say, and it reads the same whether the camera blipped a minute ago
  /// or died yesterday morning; "no recording for 1d 5h" cannot be misread.
  private func cameraItem(_ camera: NodeStatus.Camera) -> NSMenuItem {
    let detail: String
    if !camera.enabled {
      detail = "disabled"
    } else if !camera.record {
      detail = "live only"
    } else if let stale = camera.staleness, stale > NodeStatus.staleAfter {
      let ago = stale.isInfinite ? "ever" : (Self.duration.string(from: stale) ?? "a while")
      detail = stale.isInfinite ? "no recording ever" : "no recording for \(ago)"
    } else {
      detail = "recording"
    }

    let item = NSMenuItem(title: "\(camera.name) — \(detail)", action: nil, keyEquivalent: "")
    item.isEnabled = false
    let alarming = camera.enabled && camera.record
      && (camera.staleness ?? 0) > NodeStatus.staleAfter
    if alarming {
      item.attributedTitle = NSAttributedString(
        string: item.title,
        attributes: [.foregroundColor: NSColor.systemRed])
    }
    return item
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

  @objc private func checkForUpdates() { updater.checkForUpdates() }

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
    if LoginItem.needsApproval {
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
