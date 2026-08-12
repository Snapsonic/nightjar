import Foundation

/// Runs one long-lived child process and keeps it running.
///
/// This replaces a launchd LaunchAgent plus a hand-written shell wrapper per
/// service. Two behaviours are carried over deliberately from the setup it
/// replaces, because both were learned from this deployment failing:
///
///   - go2rtc can panic in its Nest extend timer, so it needs restarting on
///     crash rather than being assumed to stay up (run-go2rtc.sh does this in
///     a `while true` loop).
///   - Restarts back off. A service that cannot start must not be respawned in
///     a tight loop, and launchd's KeepAlive throttling is what was quietly
///     providing that until now.
///
/// Deliberately NOT carried over: `exec pnpm --filter @nightjar/node start`.
/// A packaged app cannot depend on a package manager, a repo checkout, or
/// /opt/homebrew being on PATH.
/// Main-actor isolated: every state change drives the menu bar, and Swift 6
/// will not let a termination handler on an arbitrary thread touch it otherwise.
@MainActor
final class Supervisor {
  enum State: Equatable {
    case stopped
    case running(pid: Int32, since: Date)
    case backingOff(until: Date, lastExit: Int32)
  }

  let name: String
  private let executable: URL
  private let arguments: [String]
  private let environment: [String: String]
  private let logFile: URL

  private var process: Process?
  private var outputPipe: Pipe?
  private let log: LogWriter
  private var stopping = false
  private var backoff: TimeInterval = 1
  private let backoffCap: TimeInterval = 30
  /// A run this long is treated as healthy and resets the backoff — the same
  /// idea as the recorder's STABLE_MS, and for the same reason: a process that
  /// worked for a while and then died is a fresh failure, not an escalating one.
  private let stableInterval: TimeInterval = 30

  private(set) var state: State = .stopped {
    didSet { if state != oldValue { onStateChange?(state) } }
  }
  var onStateChange: ((State) -> Void)?

  init(
    name: String,
    executable: URL,
    arguments: [String] = [],
    environment: [String: String] = [:],
    logFile: URL
  ) {
    self.name = name
    self.executable = executable
    self.arguments = arguments
    self.environment = environment
    self.logFile = logFile
    self.log = LogWriter(url: logFile)
  }

  func start() {
    stopping = false
    spawn()
  }

  /// Ask the child to exit and stay stopped. SIGTERM rather than SIGKILL: the
  /// node saves learned state on SIGTERM (scenery tracks, open segments), and
  /// killing it outright throws that away.
  func stop() {
    stopping = true
    guard let process, process.isRunning else {
      state = .stopped
      return
    }
    process.terminate()
  }

  private func spawn() {
    guard !stopping else { return }
    let process = Process()
    process.executableURL = executable
    process.arguments = arguments
    process.environment = environment

    // Output goes through a pipe rather than straight to the file, so the log
    // can actually be rotated — see LogWriter. Both streams share one pipe
    // because they share one file, and interleaving them keeps a warning next
    // to the line that caused it.
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    let writer = self.log
    pipe.fileHandleForReading.readabilityHandler = { handle in
      let data = handle.availableData
      // Empty read means EOF: the child is gone, so stop listening rather than
      // spinning on a dead descriptor.
      if data.isEmpty {
        handle.readabilityHandler = nil
        return
      }
      writer.write(data)
    }
    self.outputPipe = pipe

    // Runs on an arbitrary thread. Capture only the exit status, which is
    // Sendable, and hop to the main actor rather than carrying the Process.
    process.terminationHandler = { [weak self] finished in
      let status = finished.terminationStatus
      Task { @MainActor in self?.childExited(status: status) }
    }

    do {
      try process.run()
      self.process = process
      state = .running(pid: process.processIdentifier, since: Date())
    } catch {
      // Could not even launch — treat it as an exit so the backoff applies
      // rather than spinning.
      childExited(status: -1)
    }
  }

  private func childExited(status code: Int32) {
    // Release the reader before the next spawn installs its own, otherwise
    // each restart leaves a handler behind on a descriptor nobody closes.
    outputPipe?.fileHandleForReading.readabilityHandler = nil
    outputPipe = nil

    if stopping {
      state = .stopped
      return
    }
    if case .running(_, let since) = state, Date().timeIntervalSince(since) > stableInterval {
      backoff = 1
    }
    let delay = backoff
    backoff = min(backoff * 2, backoffCap)
    state = .backingOff(until: Date().addingTimeInterval(delay), lastExit: code)
    Task { @MainActor [weak self] in
      // `Task.sleep(for:)` needs macOS 13; the nanosecond form goes back
      // further, and this app supports 12 so it can run on Intel Macs that
      // never got a newer OS.
      try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
      self?.spawn()
    }
  }
}
