import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSMenuItemValidation {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    super.applicationWillFinishLaunching(notification)

    // Read the bundled icon directly instead of reusing the cached Dock icon.
    if let iconURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
       let icon = NSImage(contentsOf: iconURL) {
      NSApp.applicationIconImage = icon
    }
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    showMainWindow(nil)
    return false
  }

  @objc func showMainWindow(_ sender: Any?) {
    guard let window = mainFlutterWindow,
          (window as? MainFlutterWindow)?.desktopBridge?.isExiting != true else { return }
    if window.isMiniaturized { window.deminiaturize(sender) }
    window.makeKeyAndOrderFront(sender)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc func openSettings(_ sender: Any?) {
    (mainFlutterWindow as? MainFlutterWindow)?.desktopBridge?.openSettings()
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    let bridge = (mainFlutterWindow as? MainFlutterWindow)?.desktopBridge
    if menuItem.action == #selector(openSettings(_:)) {
      return bridge?.isReady == true && bridge?.isExiting == false
    }
    return bridge?.isExiting != true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
