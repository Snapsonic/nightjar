// swift-tools-version: 6.0
import PackageDescription

// SwiftPM rather than an .xcodeproj: the bundle is assembled by build.sh, so
// the whole app builds headlessly (CI, a release script, or over SSH) with no
// project file to merge-conflict over.
let package = Package(
  name: "Nightjar",
  platforms: [.macOS(.v14)],
  targets: [
    .executableTarget(name: "Nightjar", path: "Sources/Nightjar"),
  ],
)
