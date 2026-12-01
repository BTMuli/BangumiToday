import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var systemProxyBridge: SystemProxyBridge?
  private(set) var desktopBridge: MacDesktopBridge?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    systemProxyBridge = SystemProxyBridge(messenger: flutterViewController.engine.binaryMessenger)
    desktopBridge = MacDesktopBridge(
      messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}
