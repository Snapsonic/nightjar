import Foundation

/// Builds the two supervised processes from what is inside the bundle.
///
/// The launchd setup this replaces needed a repo checkout, pnpm, tsx, and
/// /opt/homebrew on PATH. None of that is referenced here: every executable
/// and every path resolves inside Nightjar.app or Application Support.
@MainActor
enum Services {
  /// Local UI/API port. Overridable because a machine already running a node
  /// the old way has 8080 taken, and two nodes on one port fail in a way that
  /// looks like the app is broken rather than like a conflict.
  static var port: Int {
    let stored = UserDefaults.standard.integer(forKey: "port")
    return stored > 0 ? stored : 8080
  }

  static var localURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

  /// Whether to bring the services up on launch. Normally yes — an NVR that
  /// waits to be told to record is not doing its job. It is settable because
  /// go2rtc's ports are fixed (1984/8554/8555), so on a machine already
  /// running a node the old way, launching would fight it for the ports.
  ///   defaults write ca.nightjar.app autostart -bool false
  static var autostart: Bool {
    UserDefaults.standard.object(forKey: "autostart") as? Bool ?? true
  }

  private static var binDirectory: URL? {
    Bundle.main.resourceURL?.appendingPathComponent("bin", isDirectory: true)
  }

  /// The node reaches ffmpeg and ffprobe by bare name via spawn(), so PATH is
  /// load-bearing: point it at the bundle and nowhere else. Inheriting the
  /// user's PATH would silently pick up a Homebrew ffmpeg on this machine and
  /// find nothing at all on someone else's.
  private static func environment(_ extra: [String: String]) -> [String: String] {
    var env = [
      "PATH": binDirectory?.path ?? "/usr/bin:/bin",
      "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
      // Pinned rather than inherited so log timestamps do not shift under the
      // node when the host's timezone changes.
      "TZ": TimeZone.current.identifier,
    ]
    // Publishable cloud settings, baked at build time when present. The Google
    // client secret is deliberately NOT among these: it cannot be meaningfully
    // kept inside a distributed .app, so it stays out of one.
    for key in ["NIGHTJAR_SUPABASE_URL", "NIGHTJAR_SUPABASE_ANON_KEY"] {
      if let value = Bundle.main.object(forInfoDictionaryKey: key) as? String, !value.isEmpty {
        env[key] = value
      }
    }
    env.merge(extra) { _, new in new }
    return env
  }

  /// go2rtc reads the config file the node writes, so the node owns that file
  /// and go2rtc is only ever pointed at it.
  static func makeGo2rtc() -> Supervisor? {
    guard let bin = binDirectory?.appendingPathComponent("go2rtc") else { return nil }
    return Supervisor(
      name: "go2rtc",
      executable: bin,
      arguments: ["-config", Paths.go2rtc.appendingPathComponent("go2rtc.yaml").path],
      environment: environment([:]),
      logFile: Paths.go2rtcLog
    )
  }

  static func makeNode() -> Supervisor? {
    guard let bin = binDirectory?.appendingPathComponent("node"),
      let main = Bundle.main.resourceURL?
        .appendingPathComponent("node/main.js")
    else { return nil }
    let models = Bundle.main.resourceURL!.appendingPathComponent("node/models")
    return Supervisor(
      name: "node",
      executable: bin,
      arguments: [main.path],
      environment: environment([
        "CONFIG_DIR": Paths.config.path,
        "DB_DIR": Paths.db.path,
        "GO2RTC_CONFIG_DIR": Paths.go2rtc.path,
        "PORT": String(port),
        // The detection model is the one path that used to resolve relative to
        // the TypeScript source; inside the bundle there is no source tree.
        "NIGHTJAR_MODEL_DIR": models.path,
      ]),
      logFile: Paths.nodeLog
    )
  }
}
