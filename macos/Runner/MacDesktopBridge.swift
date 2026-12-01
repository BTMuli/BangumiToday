import Cocoa
import FlutterMacOS

final class MacDesktopBridge {
  private let channel: FlutterMethodChannel
  private(set) var isReady = false
  private(set) var isExiting = false

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "ink.btmuli/desktop", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "menuBarIcon":
        result(self.menuBarIcon())
      case "setReady":
        guard let ready = call.arguments as? Bool else {
          result(FlutterError(code: "invalid_arguments", message: "ready must be a boolean", details: nil))
          return
        }
        self.isReady = ready
        result(nil)
      case "prepareForExit":
        self.isExiting = true
        self.isReady = false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func openSettings() {
    guard isReady && !isExiting else { return }
    channel.invokeMethod("openSettings", arguments: nil)
  }

  private func menuBarIcon() -> String? {
    guard let symbol = NSImage(systemSymbolName: "play.tv", accessibilityDescription: nil),
          let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    // An 18 pt template with 2x backing pixels stays sharp on Retina displays.
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let bounds = NSRect(x: 0, y: 0, width: 36, height: 36)
    context.cgContext.clear(bounds)
    symbol.draw(in: bounds)
    NSGraphicsContext.restoreGraphicsState()
    bitmap.size = NSSize(width: 18, height: 18)
    return bitmap.representation(using: .png, properties: [:])?.base64EncodedString()
  }
}
