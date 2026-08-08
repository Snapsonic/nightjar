import Darwin
import Foundation

// PROC_PIDPATHINFO_MAXSIZE is a C macro and does not import into Swift.
private let maxPathSize = 4 * MAXPATHLEN

/// Finds and clears leftover children from a previous run of this app.
///
/// `applicationWillTerminate` stops the node and go2rtc on a normal quit, but
/// that path does not run when the app is force quit, killed, or crashes. The
/// children then reparent to launchd and keep going: still holding 1984, 8554
/// and 8080, still recording, still writing to the database. The next launch
/// finds its ports taken, the supervisor backs off, and the menu bar reports a
/// problem whose cause is invisible — an identical-looking go2rtc that nobody
/// owns.
///
/// This happened during development from a plain `pkill` on the app, which is
/// exactly what a crash looks like to the children.
///
/// Matching is by executable path inside this bundle, so it can never touch a
/// go2rtc or node the user installed themselves.
enum Orphans {
  /// Terminate any process running one of our bundled executables that is not
  /// a child of this process.
  ///
  /// SIGTERM, never SIGKILL — the node saves its scenery model and closes open
  /// segments on SIGTERM, and an orphan is still holding real state worth
  /// letting it write out.
  @discardableResult
  static func reap(binariesUnder resources: URL, log: (String) -> Void = { _ in }) -> Int {
    let ours = resources.standardizedFileURL.path
    let me = getpid()
    var killed = 0

    for pid in allPIDs() where pid != me {
      guard let path = executablePath(of: pid), path.hasPrefix(ours) else { continue }
      // Children of this process are supervised and must be left alone.
      if parent(of: pid) == me { continue }
      log("terminating orphan pid \(pid): \(path)")
      kill(pid, SIGTERM)
      killed += 1
    }

    // Give them a moment to exit so the ports are free before the supervisors
    // try to bind. Without this the first spawn races the dying orphan.
    if killed > 0 { Thread.sleep(forTimeInterval: 1.5) }
    return killed
  }

  private static func allPIDs() -> [pid_t] {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return [] }
    // Ask for headroom: processes can appear between the two calls.
    var pids = [pid_t](repeating: 0, count: Int(count) + 64)
    let bytes = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard bytes > 0 else { return [] }
    return Array(pids.prefix(Int(bytes) / MemoryLayout<pid_t>.size)).filter { $0 > 0 }
  }

  private static func executablePath(of pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: Int(maxPathSize))
    let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard length > 0 else { return nil }
    return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  private static func parent(of pid: pid_t) -> pid_t? {
    var info = proc_bsdinfo()
    let size = MemoryLayout<proc_bsdinfo>.size
    let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size))
    guard read == Int32(size) else { return nil }
    return pid_t(info.pbi_ppid)
  }
}
