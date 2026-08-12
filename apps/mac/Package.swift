// swift-tools-version: 6.0
import PackageDescription

// SwiftPM rather than an .xcodeproj: the bundle is assembled by build.sh, so
// the whole app builds headlessly (CI, a release script, or over SSH) with no
// project file to merge-conflict over.
let package = Package(
  name: "Nightjar",
  platforms: [.macOS(.v12)],
  dependencies: [
    // Over-the-air updates. Pinned to a major version rather than a commit:
    // this is the component that decides what code runs on other people's
    // machines, so it is worth taking security fixes from.
    .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.9.0"),
  ],
  targets: [
    .executableTarget(
      name: "Nightjar",
      dependencies: [.product(name: "Sparkle", package: "Sparkle")],
      path: "Sources/Nightjar"),
  ],
)
