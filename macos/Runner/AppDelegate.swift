import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSMenuItemValidation {
  private var terminationPending = false
  private var terminationApproved = false
  private var exitRequestCompletions: [(Bool) -> Void] = []

  /// Keep app exit bound to the root, independent of the last-created engine.
  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if terminationApproved { return .terminateNow }
    if terminationPending { return .terminateLater }
    guard let bridge = (mainFlutterWindow as? MainFlutterWindow)?.desktopBridge else {
      finishExplicitExitRequests(false)
      return .terminateCancel
    }
    terminationPending = true
    bridge.requestApplicationExit { [weak self] allowed in
      // Always finish after applicationShouldTerminate returned .terminateLater.
      DispatchQueue.main.async { self?.finishTermination(allowed) }
    }
    return .terminateLater
  }

  func requestApplicationExit(completion: @escaping (Bool) -> Void) {
    if terminationApproved { completion(true); return }
    exitRequestCompletions.append(completion)
    if !terminationPending { NSApp.terminate(nil) }
  }

  private func finishTermination(_ allowed: Bool) {
    guard terminationPending else { return }
    terminationPending = false
    terminationApproved = allowed
    // reply(true) may terminate synchronously. Send channel replies first.
    finishExplicitExitRequests(allowed)
    NSApp.reply(toApplicationShouldTerminate: allowed)
  }

  private func finishExplicitExitRequests(_ allowed: Bool) {
    let completions = exitRequestCompletions
    exitRequestCompletions.removeAll()
    for completion in completions { completion(allowed) }
  }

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
    guard !terminationPending && !terminationApproved, let window = mainFlutterWindow,
          (window as? MainFlutterWindow)?.desktopBridge?.isExiting != true else { return }
    if window.isMiniaturized { window.deminiaturize(sender) }
    window.makeKeyAndOrderFront(sender)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc func openSettings(_ sender: Any?) {
    guard !terminationPending && !terminationApproved else { return }
    (mainFlutterWindow as? MainFlutterWindow)?.desktopBridge?.openSettings()
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if terminationPending || terminationApproved { return false }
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
