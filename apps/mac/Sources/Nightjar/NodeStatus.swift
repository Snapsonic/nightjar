import Foundation

/// Polls the node's own status API so the menu bar can report cameras, not
/// just processes.
///
/// Until now the icon reflected whether `node` and `go2rtc` were running, which
/// is a much weaker claim than it appears: both were running happily while one
/// camera had recorded nothing for twenty-nine hours. Everything looked
/// healthy because, at the level the app was watching, everything was.
///
/// The node already knows. It just had no way to say so.
@MainActor
final class NodeStatus {
  struct Camera: Sendable {
    let id: String
    let name: String
    let enabled: Bool
    let record: Bool
    let online: Bool
    let lastSegmentAt: Date?

    /// How stale this camera's recording is, or nil if it is not expected to
    /// be recording at all.
    var staleness: TimeInterval? {
      guard enabled, record else { return nil }
      guard let last = lastSegmentAt else { return .infinity }
      return Date().timeIntervalSince(last)
    }
  }

  /// Segments are a minute long, so a couple of minutes of slack covers an
  /// ordinary ffmpeg restart. Beyond this something is wrong rather than busy.
  static let staleAfter: TimeInterval = 5 * 60

  private(set) var cameras: [Camera] = []
  private(set) var reachable = false
  private var timer: Timer?
  var onChange: (() -> Void)?

  /// Cameras that should be recording and are not.
  var stale: [Camera] {
    cameras.filter { ($0.staleness ?? 0) > Self.staleAfter }
  }

  func start() {
    let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
      Task { @MainActor in await self?.poll() }
    }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
    Task { await poll() }
  }

  func stop() {
    timer?.invalidate()
    timer = nil
    cameras = []
    reachable = false
    onChange?()
  }

  func poll() async {
    let url = Services.localURL.appendingPathComponent("api/status")
    var request = URLRequest(url: url)
    // The node is on loopback; a long default timeout would leave the menu
    // showing stale figures while the app waits on a process that is wedged.
    request.timeoutInterval = 5

    do {
      let (data, response) = try await URLSession.shared.data(for: request)
      guard (response as? HTTPURLResponse)?.statusCode == 200 else {
        reachable = false
        onChange?()
        return
      }
      cameras = try Self.parse(data)
      reachable = true
    } catch {
      // Not an error worth surfacing on its own: the node is restarting, or
      // has not bound its port yet. The supervisor state already says so.
      reachable = false
    }
    onChange?()
  }

  nonisolated private static func parse(_ data: Data) throws -> [Camera] {
    struct Payload: Decodable {
      struct Item: Decodable {
        let id: String
        let name: String?
        let enabled: Bool?
        let record: Bool?
        let online: Bool?
        /// Milliseconds since the epoch, matching the segment index.
        let lastSegmentAt: Double?
      }
      let cameras: [Item]
    }
    let payload = try JSONDecoder().decode(Payload.self, from: data)
    return payload.cameras.map {
      Camera(
        id: $0.id,
        name: $0.name ?? String($0.id.prefix(8)),
        enabled: $0.enabled ?? true,
        record: $0.record ?? true,
        online: $0.online ?? false,
        lastSegmentAt: $0.lastSegmentAt.map { Date(timeIntervalSince1970: $0 / 1000) })
    }
  }
}
