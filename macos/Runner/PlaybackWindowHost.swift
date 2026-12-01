import Cocoa
import FlutterMacOS
import file_selector_macos
import irondash_engine_context
import media_kit_libs_macos_video
import media_kit_video
import package_info_plus
import screen_retriever_macos
import super_native_extensions
import system_theme
import url_launcher_macos
import wakelock_plus
import window_manager

/// Owns only child-window plugins and materials; application services stay on the root engine.
final class PlaybackWindowHost {
  private struct Child {
    let bridge: MacDesktopBridge
    let closeObserver: NSObjectProtocol
  }
  private var children: [ObjectIdentifier: Child] = [:]

  func attach(_ controller: FlutterViewController) {
    guard let window = controller.view.window else {
      NSLog("Cannot initialize playback window before it is attached")
      return
    }
    registerPlugins(registry: controller)
    // Keep Flutter's content controller and responder chain, just as for the main window.
    let material = WindowMaterialController(flutterViewController: controller)
    controller.addChild(material)
    controller.view.addSubview(material.view, positioned: .below, relativeTo: nil)
    window.isOpaque = true
    window.backgroundColor = .windowBackgroundColor
    window.titlebarAppearsTransparent = false
    window.titleVisibility = .visible
    window.styleMask.remove(.fullSizeContentView)

    let bridge = MacDesktopBridge(
      window: window, material: material, messenger: controller.engine.binaryMessenger,
      role: .playback)
    let key = ObjectIdentifier(window)
    let observer = NotificationCenter.default.addObserver(
      forName: NSWindow.willCloseNotification, object: window, queue: .main
    ) { [weak self, weak window, controller] _ in
      guard let child = self?.children.removeValue(forKey: key) else { return }
      NotificationCenter.default.removeObserver(child.closeObserver)
      // window_manager strongly owns its NSWindow. Break that ownership cycle
      // only after the plugin's close notification and method reply have returned.
      // Dart has already saved state and settled mpv before allowing this close.
      DispatchQueue.main.async { [weak window, controller] in
        let engine = controller.engine
        window?.contentViewController = nil
        engine.viewController = nil
        engine.shutDownEngine()
      }
    }
    children[key] = Child(bridge: bridge, closeObserver: observer)
  }

  private func registerPlugins(registry: FlutterPluginRegistry) {
    // Keep this list aligned with playback-window dependencies when adding plugins.
    // RegisterGeneratedPlugins would replace process-wide notification delegates.
    // App links, notifications, credentials, SQLite and system proxy watching belong
    // to the root. path_provider_foundation 2.6 uses FFI and needs no Swift plugin.
    // desktop_multi_window registers its own child channels after this callback.
    FileSelectorPlugin.register(with: registry.registrar(forPlugin: "FileSelectorPlugin"))
    IrondashEngineContextPlugin.register(with: registry.registrar(forPlugin: "IrondashEngineContextPlugin"))
    MediaKitLibsMacosVideoPlugin.register(with: registry.registrar(forPlugin: "MediaKitLibsMacosVideoPlugin"))
    MediaKitVideoPlugin.register(with: registry.registrar(forPlugin: "MediaKitVideoPlugin"))
    FPPPackageInfoPlusPlugin.register(with: registry.registrar(forPlugin: "FPPPackageInfoPlusPlugin"))
    ScreenRetrieverMacosPlugin.register(with: registry.registrar(forPlugin: "ScreenRetrieverMacosPlugin"))
    SuperNativeExtensionsPlugin.register(with: registry.registrar(forPlugin: "SuperNativeExtensionsPlugin"))
    SystemThemePlugin.register(with: registry.registrar(forPlugin: "SystemThemePlugin"))
    UrlLauncherPlugin.register(with: registry.registrar(forPlugin: "UrlLauncherPlugin"))
    WakelockPlusMacosPlugin.register(with: registry.registrar(forPlugin: "WakelockPlusMacosPlugin"))
    WindowManagerPlugin.register(with: registry.registrar(forPlugin: "WindowManagerPlugin"))
  }

  deinit {
    for child in children.values {
      NotificationCenter.default.removeObserver(child.closeObserver)
    }
  }
}
