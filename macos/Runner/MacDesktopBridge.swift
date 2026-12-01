import Cocoa
import FlutterMacOS

final class MacDesktopBridge {
  enum Role { case main, playback }

  private let channel: FlutterMethodChannel
  private weak var window: NSWindow?
  private let material: WindowMaterialController
  private let role: Role
  private(set) var isReady = false
  private(set) var isExiting = false

  init(window: NSWindow, material: WindowMaterialController, messenger: FlutterBinaryMessenger,
       role: Role = .main) {
    self.window = window
    self.material = material
    self.role = role
    channel = FlutterMethodChannel(name: "ink.btmuli/desktop", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      switch call.method {
      case "menuBarIcon":
        guard self.role == .main else { result(FlutterMethodNotImplemented); return }
        result(self.menuBarIcon())
      case "initializeMaterial":
        _ = self.material.view
        self.material.resetRegions()
        result(self.material.backend)
      case "setGlassRegion":
        guard let arguments = call.arguments as? [String: Any],
              let id = arguments["id"] as? String,
              let kindName = arguments["kind"] as? String,
              let kind = WindowMaterialController.RegionKind(rawValue: kindName),
              let x = arguments["x"] as? Double,
              let y = arguments["y"] as? Double,
              let width = arguments["width"] as? Double,
              let height = arguments["height"] as? Double,
              let radius = arguments["radius"] as? Double,
              [x, y, width, height, radius].allSatisfy({ $0.isFinite }),
              width >= 0, height >= 0, radius >= 0 else {
          result(FlutterError(code: "invalid_arguments", message: "Invalid glass region", details: nil))
          return
        }
        self.material.setRegion(
          id: id, kind: kind, bounds: NSRect(x: x, y: y, width: width, height: height), radius: radius)
        result(nil)
      case "removeGlassRegion":
        guard let id = call.arguments as? String else {
          result(FlutterError(code: "invalid_arguments", message: "id must be a string", details: nil))
          return
        }
        self.material.removeRegion(id: id)
        result(nil)
      case "setMaterialAppearance":
        guard let arguments = call.arguments as? [String: Any],
              let dark = arguments["dark"] as? Bool else {
          result(FlutterError(code: "invalid_arguments", message: "dark must be a boolean", details: nil))
          return
        }
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        self.window?.appearance = appearance
        self.material.view.appearance = appearance
        self.material.view.needsDisplay = true
        result(nil)
      case "getWindowFrameInsets":
        guard let window = self.window else {
          result(FlutterError(code: "window_closed", message: "Window is closed", details: nil))
          return
        }
        result([
          "width": Double(max(0, window.frame.width - window.contentLayoutRect.width)),
          "height": Double(max(0, window.frame.height - window.contentLayoutRect.height))
        ])
      case "closeUnstartedWindow":
        guard self.role == .playback else { result(FlutterMethodNotImplemented); return }
        // Only the no-Player startup failure path uses this after reporting its
        // generation closed. window_manager may not have initialized, so bypass
        // its should-close interception and let the host's willClose cleanup run.
        result(nil)
        DispatchQueue.main.async { [weak window = self.window] in window?.close() }
      case "requestApplicationExit":
        guard self.role == .main, let app = NSApp.delegate as? AppDelegate else {
          result(FlutterMethodNotImplemented)
          return
        }
        app.requestApplicationExit { allowed in result(allowed) }
      case "setReady":
        guard self.role == .main else { result(FlutterMethodNotImplemented); return }
        guard let ready = call.arguments as? Bool else {
          result(FlutterError(code: "invalid_arguments", message: "ready must be a boolean", details: nil))
          return
        }
        self.isReady = ready
        result(nil)
      case "prepareForExit":
        guard self.role == .main else { result(FlutterMethodNotImplemented); return }
        self.isExiting = true
        self.isReady = false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func openSettings() {
    guard role == .main && isReady && !isExiting else { return }
    channel.invokeMethod("openSettings", arguments: nil)
  }

  func requestApplicationExit(completion: @escaping (Bool) -> Void) {
    guard role == .main else { completion(false); return }
    // This handler is installed on the root before background services initialize.
    // Readiness controls menu actions, never whether resource cleanup may be skipped.
    channel.invokeMethod("requestApplicationExit", arguments: nil) { response in
      guard let allowed = response as? Bool else {
        NSLog("Root engine did not confirm application exit; preserving the application")
        completion(false)
        return
      }
      completion(allowed)
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
  }

  private func menuBarIcon() -> String? {
    guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 36, pixelsHigh: 36,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return nil }
    // Adapt the app logo's C-shaped ring and RSS waves without its gradient
    // tile. The tray marks this transparent image as a system-tinted template.
    let drawing = context.cgContext
    drawing.clear(CGRect(x: 0, y: 0, width: 36, height: 36))
    drawing.scaleBy(x: 2, y: 2)
    drawing.setFillColor(NSColor.black.cgColor)
    drawing.setStrokeColor(NSColor.black.cgColor)

    let center = CGPoint(x: 9, y: 9)
    let ring = CGMutablePath()
    ring.addArc(center: center, radius: 7, startAngle: .pi / 2,
                endAngle: 0, clockwise: false)
    ring.addLine(to: CGPoint(x: 12.5, y: 9))
    ring.addArc(center: center, radius: 3.5, startAngle: 0,
                endAngle: .pi / 2, clockwise: true)
    ring.closeSubpath()
    drawing.addPath(ring)
    drawing.fillPath()

    let broadcast = CGPoint(x: 11.25, y: 11.25)
    drawing.setLineWidth(0.9)
    drawing.setLineCap(.round)
    for radius: CGFloat in [2.25, 4.25] {
      drawing.addArc(center: broadcast, radius: radius, startAngle: 0,
                     endAngle: .pi / 2, clockwise: false)
      drawing.strokePath()
    }
    drawing.fillEllipse(in: CGRect(x: 10.65, y: 10.65, width: 1.2, height: 1.2))

    // An 18 pt template with 2x backing pixels stays sharp on Retina displays.
    bitmap.size = NSSize(width: 18, height: 18)
    return bitmap.representation(using: .png, properties: [:])?.base64EncodedString()
  }
}
