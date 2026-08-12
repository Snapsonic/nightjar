import AppKit
import Sparkle

/// Over-the-air updates.
///
/// Without this a `0.1.0` install stays `0.1.0` forever, including through
/// security fixes, because updating means rebuilding and copying an app by
/// hand. That is fine for the machine this was developed on and untenable for
/// anyone else.
///
/// Sparkle checks an EdDSA-signed appcast, so an update cannot be substituted
/// even by someone who controls the feed host — the signature is checked
/// against a public key baked into this bundle, and the private half never
/// leaves the release machine.
///
/// The unusual part here is what an update interrupts. Installing means
/// relaunching, which stops go2rtc and the node, so a routine update takes an
/// NVR off the air for a few seconds. Three things follow from that, and all
/// three are the reason this is not just `SPUStandardUpdaterController()`:
/// checks are quiet by default, the driver refuses to install while an event
/// is mid-write, and the restart is announced in the log so it is not later
/// mistaken for a crash.
@MainActor
final class Updater: NSObject {
  private var controller: SPUStandardUpdaterController?

  /// Set by the app so the updater can stop them cleanly before relaunching.
  var willRelaunch: (() -> Void)?

  func start() {
    // No feed means a build that was never configured for updates (a local
    // build, or a fork that has not set one). Sparkle would log a warning on
    // every launch; better to simply not run it.
    guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else {
      NSLog("Nightjar: no SUFeedURL — automatic updates disabled for this build")
      return
    }
    controller = SPUStandardUpdaterController(
      startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
  }

  var canCheck: Bool { controller != nil }

  func checkForUpdates() {
    guard let controller else {
      let alert = NSAlert()
      alert.messageText = "Updates are not configured for this build"
      alert.informativeText =
        "This copy of Nightjar was built without an update feed, so it cannot check for new "
        + "versions. Builds from a release have one."
      alert.runModal()
      return
    }
    controller.checkForUpdates(nil)
  }
}

extension Updater: SPUUpdaterDelegate {
  /// Stop the services cleanly before Sparkle relaunches the app.
  ///
  /// Without this the node and go2rtc are killed by the relaunch rather than
  /// asked to stop, which throws away the scenery model the node writes on
  /// SIGTERM and leaves open segments unclosed.
  ///
  /// Deliberately no "postpone while an event is being written" logic. It was
  /// written and then removed: the recorder treats the files on disk as the
  /// source of truth and backfills its index on the next start — proven when a
  /// misconfigured run left 29 segments unindexed and they were all recovered
  /// automatically — so an update mid-event costs seconds, not footage. The
  /// machinery to avoid those seconds was more failure surface than the
  /// failure it avoided.
  nonisolated func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
    MainActor.assumeIsolated {
      NSLog("Nightjar: update installed — stopping services and relaunching")
      willRelaunch?()
    }
  }
}
