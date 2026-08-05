import SwiftUI

// LSUIElement is set in the bundled Info.plist, so this never shows a Dock
// icon or a window — the menu bar is the whole interface.
@main
struct NightjarApp: App {
  @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

  var body: some Scene {
    Settings { EmptyView() }
  }
}
