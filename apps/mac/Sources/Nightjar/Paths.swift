import Foundation

/// Where a packaged node keeps its state.
///
/// The node takes every location from the environment (CONFIG_DIR, DB_DIR,
/// GO2RTC_CONFIG_DIR) and today those all point inside a git checkout, which is
/// the single biggest thing standing between "works on the developer's mini"
/// and "someone else can install this". Under the app they move to Application
/// Support, so the checkout is not part of the runtime.
///
/// Recordings are the exception worth thinking about: they grow to whatever the
/// retention settings allow, which is not something to put in Application
/// Support by default. That stays user-selectable, defaulting to Movies.
enum Paths {
  static let appName = "Nightjar"

  static var support: URL {
    FileManager.default
      .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(appName, isDirectory: true)
  }

  static var config: URL { support.appendingPathComponent("config", isDirectory: true) }
  static var db: URL { support.appendingPathComponent("db", isDirectory: true) }
  static var go2rtc: URL { support.appendingPathComponent("go2rtc", isDirectory: true) }
  static var logs: URL { support.appendingPathComponent("logs", isDirectory: true) }

  /// Big and user-visible, so not buried in Application Support.
  static var defaultRecordings: URL {
    FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
      .appendingPathComponent(appName, isDirectory: true)
  }

  static var nodeLog: URL { logs.appendingPathComponent("node.log") }
  static var go2rtcLog: URL { logs.appendingPathComponent("go2rtc.log") }

  /// Executables shipped inside the bundle: the node runtime, go2rtc, ffmpeg.
  /// Resolved from the bundle so nothing depends on Homebrew being installed —
  /// the current setup needs /opt/homebrew on PATH, which a normal user has no
  /// reason to have.
  static func bundled(_ name: String) -> URL? {
    Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "bin")
  }

  static func ensureDirectories() throws {
    for dir in [support, config, db, go2rtc, logs] {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
  }
}
