import FlutterMacOS
import Foundation
import SystemConfiguration

/// Reads a static snapshot; PAC URLs and authentication data never cross the channel.
final class SystemProxyBridge: NSObject, FlutterStreamHandler {
  private let methods: FlutterMethodChannel
  private let events: FlutterEventChannel
  private var store: SCDynamicStore?
  private var sink: FlutterEventSink?

  init(messenger: FlutterBinaryMessenger) {
    methods = FlutterMethodChannel(name: "ink.btmuli/system_proxy", binaryMessenger: messenger)
    events = FlutterEventChannel(name: "ink.btmuli/system_proxy/changes", binaryMessenger: messenger)
    super.init()
    methods.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      guard call.method == "read" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard let proxies = SCDynamicStoreCopyProxies(nil) as? [String: Any] else {
        result(FlutterError(code: "read_failed", message: "Cannot read system proxies", details: nil))
        return
      }
      result(self.snapshot(proxies))
    }
    events.setStreamHandler(self)
  }

  private func snapshot(_ proxies: [String: Any]) -> [String: Any] {
    func enabled(_ key: CFString) -> Bool {
      return (proxies[key as String] as? NSNumber)?.boolValue ?? false
    }
    func value(_ key: CFString) -> Any { return proxies[key as String] ?? NSNull() }
    return [
      "httpEnabled": enabled(kSCPropNetProxiesHTTPEnable),
      "httpHost": value(kSCPropNetProxiesHTTPProxy),
      "httpPort": value(kSCPropNetProxiesHTTPPort),
      "httpsEnabled": enabled(kSCPropNetProxiesHTTPSEnable),
      "httpsHost": value(kSCPropNetProxiesHTTPSProxy),
      "httpsPort": value(kSCPropNetProxiesHTTPSPort),
      "exceptions": proxies[kSCPropNetProxiesExceptionsList as String] as? [String] ?? [],
      "excludeSimpleHostnames": enabled(kSCPropNetProxiesExcludeSimpleHostnames),
      "pacEnabled": enabled(kSCPropNetProxiesProxyAutoConfigEnable),
      "autoDiscoveryEnabled": enabled(kSCPropNetProxiesProxyAutoDiscoveryEnable),
      "socksEnabled": enabled(kSCPropNetProxiesSOCKSEnable),
    ]
  }

  func onListen(withArguments arguments: Any?, eventSink: @escaping FlutterEventSink) -> FlutterError? {
    stopWatching()
    var context = SCDynamicStoreContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
      retain: nil, release: nil, copyDescription: nil)
    guard let store = SCDynamicStoreCreate(nil, "ink.btmuli.system-proxy" as CFString, {
      _, _, info in
      guard let info = info else { return }
      let bridge = Unmanaged<SystemProxyBridge>.fromOpaque(info).takeUnretainedValue()
      bridge.sink?(true)
    }, &context) else {
      return FlutterError(code: "watch_failed", message: "Cannot create proxy monitor", details: nil)
    }
    let keys = [SCDynamicStoreKeyCreateProxies(nil)] as CFArray
    guard SCDynamicStoreSetNotificationKeys(store, keys, nil),
          SCDynamicStoreSetDispatchQueue(store, DispatchQueue.main) else {
      SCDynamicStoreSetDispatchQueue(store, nil)
      return FlutterError(code: "watch_failed", message: "Cannot watch system proxies", details: nil)
    }
    self.store = store
    sink = eventSink
    // Refresh after subscribing too, so changes between initial read and watch are not lost.
    eventSink(true)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopWatching()
    return nil
  }

  private func stopWatching() {
    if let store = store { SCDynamicStoreSetDispatchQueue(store, nil) }
    store = nil
    sink = nil
  }
}
