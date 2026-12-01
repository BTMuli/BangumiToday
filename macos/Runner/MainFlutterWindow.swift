import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var systemProxyBridge: SystemProxyBridge?
  private(set) var desktopBridge: MacDesktopBridge?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    let material = WindowMaterialController(flutterViewController: flutterViewController)
    self.contentViewController = flutterViewController
    flutterViewController.addChild(material)
    flutterViewController.view.addSubview(material.view, positioned: .below, relativeTo: nil)
    self.setFrame(windowFrame, display: true)
    isOpaque = true
    backgroundColor = .windowBackgroundColor
    titlebarAppearsTransparent = false
    titleVisibility = .visible
    styleMask.remove(.fullSizeContentView)

    RegisterGeneratedPlugins(registry: flutterViewController)
    systemProxyBridge = SystemProxyBridge(messenger: flutterViewController.engine.binaryMessenger)
    desktopBridge = MacDesktopBridge(
      window: self, material: material, messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}
