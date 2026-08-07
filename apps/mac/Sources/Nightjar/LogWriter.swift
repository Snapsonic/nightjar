import Foundation

/// Append-with-rotation for one service's log.
///
/// The obvious implementation — hand the child process the log file as its
/// stdout — cannot rotate. Renaming a file the child already holds open just
/// renames the inode it keeps writing to, so the "rotated" file grows forever
/// and the fresh one stays empty. So the app reads the child's output and does
/// the writing itself, which is the only way the size cap can mean anything on
/// a process that runs for months.
///
/// This matters more here than in most apps. The node's log is the record of
/// why a camera stopped recording, on a machine that is already spending its
/// disk on 150GB of video, and nobody is watching either number.
final class LogWriter: @unchecked Sendable {
  private let url: URL
  private let maxBytes: Int
  private let keep: Int
  /// Serialises writes and rotation: the child's output arrives on an
  /// arbitrary queue, and a rotation half-done under a concurrent write would
  /// lose the very lines someone is trying to read.
  private let queue: DispatchQueue
  private var handle: FileHandle?
  private var written: Int = 0

  init(url: URL, maxBytes: Int = 8 * 1024 * 1024, keep: Int = 3) {
    self.url = url
    self.maxBytes = maxBytes
    self.keep = keep
    self.queue = DispatchQueue(label: "ca.nightjar.log.\(url.lastPathComponent)")
    open()
  }

  private func open() {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      fm.createFile(atPath: url.path, contents: nil)
    }
    handle = try? FileHandle(forWritingTo: url)
    // Existing bytes count toward the cap, otherwise restarting the app resets
    // the tally and a log grows without bound across restarts.
    written = (try? handle?.seekToEnd()).map { Int($0) } ?? 0
  }

  func write(_ data: Data) {
    guard !data.isEmpty else { return }
    queue.async { [self] in
      if written + data.count > maxBytes { rotate() }
      try? handle?.write(contentsOf: data)
      written += data.count
    }
  }

  /// node.log -> node.log.1 -> node.log.2, oldest discarded.
  private func rotate() {
    let fm = FileManager.default
    try? handle?.close()
    handle = nil

    // Walk downwards so a file is never overwritten before it has been moved.
    var index = keep
    while index >= 1 {
      let older = url.appendingPathExtension("\(index)")
      let newer = index == 1 ? url : url.appendingPathExtension("\(index - 1)")
      if index == keep { try? fm.removeItem(at: older) }
      if fm.fileExists(atPath: newer.path) {
        try? fm.moveItem(at: newer, to: older)
      }
      index -= 1
    }

    written = 0
    open()
  }

  func close() {
    queue.sync {
      try? handle?.close()
      handle = nil
    }
  }
}
