import Foundation

/// Daily encrypted backup of the node's config, folded in from the
/// `backup-config.sh` + LaunchAgent pair it replaces.
///
/// The config directory is small and irreplaceable: it holds the node identity
/// secret and the Google/Nest refresh tokens. Lose it and the node cannot prove
/// who it is to the cloud, and every camera has to be re-authorised by hand.
/// The 150GB of video beside it is, by comparison, expendable.
///
/// The archive format is deliberately unchanged — gzipped tar, then
/// `openssl enc -aes-256-cbc -pbkdf2 -iter 300000` — so the existing archives
/// stay restorable and the documented restore command keeps working:
///
///   openssl enc -d -aes-256-cbc -pbkdf2 -iter 300000 \
///     -pass file:$HOME/.nightjar-backup-pass \
///     -in <file>.tar.gz.enc | tar xzf - -C "$HOME/Library/Application Support/Nightjar/"
///
/// `tar` and `openssl` are invoked directly rather than through a shell, the
/// same way the node and go2rtc are: no script on disk to lose, and nothing
/// that needs a PATH.
@MainActor
final class BackupService {
  /// Matches the LaunchAgent's StartCalendarInterval, so the habit of looking
  /// for a fresh archive just after 03:20 keeps working.
  private static let hour = 3
  private static let minute = 20
  nonisolated private static let keep = 14
  private static let lastRunKey = "lastBackupDay"

  private var timer: Timer?
  private(set) var lastResult: String?

  /// The paths the work needs, captured on the main actor so the detached task
  /// touches no isolated state.
  struct Snapshot: Sendable {
    let support: URL
    let config: URL
    let logs: URL
    let destination: URL
    let passphrase: URL
  }

  private var passphraseFile: URL {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".nightjar-backup-pass")
  }

  /// Overridable so a different Drive account or a plain folder can be used.
  private var destination: URL {
    if let custom = UserDefaults.standard.string(forKey: "backupDirectory") {
      return URL(fileURLWithPath: custom)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        "Library/CloudStorage/GoogleDrive-elagerway@gmail.com/My Drive/Nightjar/node-backups")
  }

  private var snapshot: Snapshot {
    Snapshot(
      support: Paths.support, config: Paths.config, logs: Paths.logs,
      destination: destination, passphrase: passphraseFile)
  }

  /// Polls rather than scheduling one far-future timer. A Mac that sleeps
  /// through 03:20 would simply miss a one-shot timer, and an NVR backup that
  /// silently stops the first time the machine sleeps is worse than none,
  /// because it looks fine.
  func start() {
    let timer = Timer(timeInterval: 600, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.runIfDue() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    runIfDue()
  }

  private func runIfDue() {
    let now = Date()
    let calendar = Calendar.current
    let today = calendar.startOfDay(for: now)
    // One per day, keyed by day, so a missed window still runs when the
    // machine wakes instead of waiting for tomorrow.
    if let last = UserDefaults.standard.object(forKey: Self.lastRunKey) as? Date,
      calendar.isDate(last, inSameDayAs: today) {
      return
    }
    guard
      let due = calendar.date(bySettingHour: Self.hour, minute: Self.minute, second: 0, of: today),
      now >= due
    else { return }

    UserDefaults.standard.set(today, forKey: Self.lastRunKey)
    Task { await run() }
  }

  /// Does the work off the main actor and returns to it only to publish the
  /// result.
  ///
  /// This is not a micro-optimisation. Measured against the real destination, a
  /// backup takes around 107 seconds: the archive lands almost immediately, but
  /// verifying it means reading it back through Google Drive's virtual
  /// filesystem, which is slow enough to look like a hang. Run inline on the
  /// main actor — as this first did — it froze the menu bar and every
  /// supervisor state change for the duration, for a 10KB file.
  @discardableResult
  func run() async -> String {
    let paths = snapshot
    let result = await Task.detached(priority: .utility) { Self.perform(paths) }.value
    lastResult = result
    Self.appendLog(result, logs: paths.logs)
    return result
  }

  // MARK: - Work (no actor isolation; runs detached)

  nonisolated private static func perform(_ paths: Snapshot) -> String {
    let fm = FileManager.default
    guard fm.fileExists(atPath: paths.passphrase.path) else {
      return "ERROR: passphrase file missing at \(paths.passphrase.path)"
    }
    // Refuse to archive a missing config: with only fourteen kept, a run of
    // empty archives would quietly push every good one out of the window.
    guard fm.fileExists(atPath: paths.config.appendingPathComponent("config.json").path) else {
      return "ERROR: no config.json at \(paths.config.path)"
    }
    if !fm.fileExists(atPath: paths.destination.path) {
      guard (try? fm.createDirectory(at: paths.destination, withIntermediateDirectories: true)) != nil
      else { return "skip: destination not reachable (Drive not mounted?)" }
    }

    let stamp = DateFormatter()
    stamp.dateFormat = "yyyyMMdd-HHmm"
    let out = paths.destination.appendingPathComponent(
      "nightjar-config-\(stamp.string(from: Date())).tar.gz.enc")

    do {
      try archive(paths, to: out)
    } catch {
      try? fm.removeItem(at: out)
      return "ERROR: \(error.localizedDescription)"
    }

    // Verify it decrypts and lists before trusting it — a backup nobody has
    // read back is a guess. This is the slow half; it is kept anyway, because
    // the failure it catches is one you would otherwise discover only while
    // restoring.
    guard verify(paths, archive: out) else {
      try? fm.removeItem(at: out)
      return "ERROR: verification failed, backup discarded"
    }

    let size = (try? fm.attributesOfItem(atPath: out.path))?[.size] as? Int ?? 0
    prune(paths)
    return "ok: \(out.lastPathComponent) (\(size) bytes)"
  }

  nonisolated private static func archive(_ paths: Snapshot, to out: URL) throws {
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["czf", "-", "-C", paths.support.path, "config"]

    let openssl = Process()
    openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    openssl.arguments = [
      "enc", "-aes-256-cbc", "-pbkdf2", "-iter", "300000", "-salt",
      "-pass", "file:\(paths.passphrase.path)", "-out", out.path,
    ]

    let joint = Pipe()
    tar.standardOutput = joint
    openssl.standardInput = joint

    try tar.run()
    try openssl.run()
    tar.waitUntilExit()
    openssl.waitUntilExit()

    guard tar.terminationStatus == 0 else {
      throw NSError(
        domain: "Nightjar", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "tar exited \(tar.terminationStatus)"])
    }
    guard openssl.terminationStatus == 0 else {
      throw NSError(
        domain: "Nightjar", code: 2,
        userInfo: [
          NSLocalizedDescriptionKey:
            "openssl exited \(openssl.terminationStatus) (write permission to the backup folder?)"
        ])
    }
  }

  nonisolated private static func verify(_ paths: Snapshot, archive: URL) -> Bool {
    let openssl = Process()
    openssl.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
    openssl.arguments = [
      "enc", "-d", "-aes-256-cbc", "-pbkdf2", "-iter", "300000",
      "-pass", "file:\(paths.passphrase.path)", "-in", archive.path,
    ]
    let tar = Process()
    tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
    tar.arguments = ["tzf", "-"]
    tar.standardOutput = FileHandle.nullDevice
    tar.standardError = FileHandle.nullDevice

    let joint = Pipe()
    openssl.standardOutput = joint
    tar.standardInput = joint

    do {
      try openssl.run()
      try tar.run()
    } catch {
      return false
    }
    openssl.waitUntilExit()
    tar.waitUntilExit()
    return openssl.terminationStatus == 0 && tar.terminationStatus == 0
  }

  nonisolated private static func prune(_ paths: Snapshot) {
    let fm = FileManager.default
    guard
      let all = try? fm.contentsOfDirectory(
        at: paths.destination, includingPropertiesForKeys: [.contentModificationDateKey])
    else { return }
    let archives =
      all
      .filter { $0.lastPathComponent.hasPrefix("nightjar-config-") }
      .sorted {
        let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        return a > b
      }
    for old in archives.dropFirst(keep) {
      try? fm.removeItem(at: old)
    }
  }

  /// Errors here were originally swallowed with `try?`, which meant a backup
  /// could run correctly and leave no trace. A log write that fails silently
  /// defeats the point of having a log.
  nonisolated private static func appendLog(_ result: String, logs: URL) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(result)\n"
    let log = logs.appendingPathComponent("backup.log")
    do {
      try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
      if !FileManager.default.fileExists(atPath: log.path) {
        FileManager.default.createFile(atPath: log.path, contents: nil)
      }
      let handle = try FileHandle(forWritingTo: log)
      defer { try? handle.close() }
      try handle.seekToEnd()
      try handle.write(contentsOf: Data(line.utf8))
    } catch {
      NSLog("Nightjar backup: could not write %@: %@", log.path, String(describing: error))
    }
  }
}
