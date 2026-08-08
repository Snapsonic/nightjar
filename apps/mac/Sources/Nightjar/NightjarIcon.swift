import AppKit

/// The Nightjar mark, drawn for the menu bar.
///
/// Traced from the same paths as `apps/web/app/icon.svg` rather than shipped as
/// an image, so it stays sharp on any display and there is no asset to keep in
/// sync with the web icon by hand.
///
/// Two deliberate departures from the web mark. The orange disc is dropped: a
/// menu bar icon has to be a template image, which macOS tints to match the
/// menu bar (and inverts when the bar is dark), so any colour we bake in is
/// discarded and a filled disc would just read as a blob. And the eye, which
/// the web icon paints in the background orange, has to become a real hole —
/// on a template only alpha survives, so an "orange" eye would be
/// indistinguishable from the head around it.
enum NightjarIcon {
  /// Menu bar icons are laid out against an 18pt square.
  private static let size = NSSize(width: 18, height: 18)

  /// The source artwork is a 64×64 viewBox with y increasing downwards, and
  /// the bird sits inside a `translate(-8,2)` group. AppKit's y increases
  /// upwards, so fold both into one mapping instead of scattering the
  /// arithmetic through the path definitions.
  private static func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
    NSPoint(x: x - 8, y: 62 - y)
  }

  /// SVG quadratic curves have one control point; NSBezierPath takes cubics.
  private static func quad(_ path: NSBezierPath, to end: NSPoint, control q: NSPoint) {
    let start = path.currentPoint
    let c1 = NSPoint(x: start.x + 2.0 / 3.0 * (q.x - start.x), y: start.y + 2.0 / 3.0 * (q.y - start.y))
    let c2 = NSPoint(x: end.x + 2.0 / 3.0 * (q.x - end.x), y: end.y + 2.0 / 3.0 * (q.y - end.y))
    path.curve(to: end, controlPoint1: c1, controlPoint2: c2)
  }

  private static func birdPath() -> NSBezierPath {
    let path = NSBezierPath()

    // Tail
    path.move(to: p(30, 50))
    path.line(to: p(12.5, 44))
    path.line(to: p(28, 38))
    path.close()

    // Body
    path.move(to: p(27, 50))
    quad(path, to: p(45, 27), control: p(27, 30))
    quad(path, to: p(56, 34), control: p(55.5, 25.5))
    quad(path, to: p(45, 47.5), control: p(56.5, 42.5))
    quad(path, to: p(27, 50), control: p(36.5, 50.5))
    path.close()

    // Head
    path.appendOval(in: NSRect(x: p(50.5, 21.5).x - 7, y: p(50.5, 21.5).y - 7, width: 14, height: 14))

    // Beak
    path.move(to: p(56, 19))
    path.line(to: p(63.5, 21.5))
    path.line(to: p(56, 24))
    path.close()

    // Eye — punched out by the even-odd rule, since it sits inside the head.
    // Note this one is NOT inside the translated group in the source, so it
    // gets the flip without the -8 shift.
    let eye = NSPoint(x: 44, y: 64 - 22)
    path.appendOval(in: NSRect(x: eye.x - 2.1, y: eye.y - 2.1, width: 4.2, height: 4.2))

    path.windingRule = .evenOdd
    return path
  }

  /// - Parameters:
  ///   - alpha: dimmed when the services are not running, so the menu bar shows
  ///     at a glance that nothing is recording without needing a second glyph.
  ///   - badge: a dot for the backing-off state — something is wrong and being
  ///     retried, which is worth distinguishing from a clean stop.
  static func image(alpha: CGFloat = 1, badge: Bool = false) -> NSImage {
    let image = NSImage(size: size)
    image.lockFocus()
    defer { image.unlockFocus() }

    let path = birdPath()
    let bounds = path.bounds

    // Fit the artwork to the icon box rather than trusting the viewBox: the
    // bird occupies only part of its 64×64 grid, and scaling by the grid would
    // leave it small and off-centre.
    let inset: CGFloat = 1
    let available = NSSize(width: size.width - inset * 2, height: size.height - inset * 2)
    let scale = min(available.width / bounds.width, available.height / bounds.height)

    let transform = NSAffineTransform()
    transform.translateX(
      by: (size.width - bounds.width * scale) / 2 - bounds.minX * scale,
      yBy: (size.height - bounds.height * scale) / 2 - bounds.minY * scale)
    transform.scaleX(by: scale, yBy: scale)
    let scaled = path.copy() as! NSBezierPath
    scaled.transform(using: transform as AffineTransform)

    NSColor.black.withAlphaComponent(alpha).setFill()
    scaled.fill()

    if badge {
      // Small: at 18pt a larger dot stops reading as a badge and starts
      // reading as part of the bird.
      let d: CGFloat = 4.5
      let origin = NSPoint(x: size.width - d, y: 0)
      // Clear a ring behind it so it separates from the tail instead of
      // merging into one shape.
      NSGraphicsContext.current?.compositingOperation = .clear
      NSBezierPath(
        ovalIn: NSRect(x: origin.x - 1, y: origin.y - 1, width: d + 2, height: d + 2)
      ).fill()
      NSGraphicsContext.current?.compositingOperation = .sourceOver
      NSColor.black.setFill()
      NSBezierPath(ovalIn: NSRect(x: origin.x, y: origin.y, width: d, height: d)).fill()
    }

    image.isTemplate = true
    return image
  }
}
