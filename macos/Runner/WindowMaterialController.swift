import Cocoa
import FlutterMacOS

/// Keeps content opaque and limits native glass to navigation/control surfaces.
final class WindowMaterialController: NSViewController {
  enum RegionKind: String { case sidebar, toolbar }

  private struct Region {
    let kind: RegionKind
    let bounds: NSRect
    let radius: CGFloat
    var material: NSView
  }

  private weak var flutterViewController: FlutterViewController?
  private var regions: [String: Region] = [:]
  private var accessibilityObserver: NSObjectProtocol?
  var backend: String {
    if needsSolidMaterial { return "solid" }
    if #available(macOS 26.0, *) { return "liquidGlass" }
    return "visualEffect"
  }

  private var needsSolidMaterial: Bool {
    NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
      || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
  }

  init(flutterViewController: FlutterViewController) {
    self.flutterViewController = flutterViewController
    super.init(nibName: nil, bundle: nil)
  }

  required init?(coder: NSCoder) { fatalError("Use init(flutterViewController:)") }

  override func loadView() {
    view = WindowBackgroundView()
    view.autoresizingMask = [.width, .height]
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    guard let flutterViewController = flutterViewController else { return }
    flutterViewController.backgroundColor = .clear
    // Keep Flutter's wrapper, responder chain and tracking areas in their
    // standard window hierarchy. This controller owns only the backdrop.
    view.frame = flutterViewController.view.bounds
    accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
      object: nil, queue: .main
    ) { [weak self] _ in self?.rebuildMaterials() }
  }

  func setRegion(id: String, kind: RegionKind, bounds: NSRect, radius: CGFloat) {
    _ = view
    if let old = regions[id], old.kind == kind, old.radius == radius {
      regions[id] = Region(kind: kind, bounds: bounds, radius: radius, material: old.material)
    } else {
      removeRegion(id: id)
      let material = makeMaterial(kind: kind, radius: radius)
      view.addSubview(material)
      regions[id] = Region(kind: kind, bounds: bounds, radius: radius, material: material)
    }
    layoutRegions()
  }

  func removeRegion(id: String) {
    regions.removeValue(forKey: id)?.material.removeFromSuperview()
  }

  func resetRegions() {
    for region in regions.values { region.material.removeFromSuperview() }
    regions.removeAll()
  }

  override func viewDidLayout() {
    super.viewDidLayout()
    layoutRegions()
  }

  private func layoutRegions() {
    for region in regions.values {
      // Flutter logical points and this flipped host both start at the top left.
      // Measure the actual content edge instead of fixing the pane width.
      let bounds = region.kind == .sidebar
        ? NSRect(x: 4, y: 4, width: max(0, region.bounds.minX - 8),
                 height: max(0, view.bounds.height - 8))
        : region.bounds
      let frame = bounds.intersection(view.bounds)
      region.material.isHidden = frame.isEmpty
      if !frame.isEmpty { region.material.frame = frame }
    }
  }

  private func makeMaterial(kind: RegionKind, radius: CGFloat) -> NSView {
    if !needsSolidMaterial {
      if #available(macOS 26.0, *) {
        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = radius
        glass.contentView = NSView()
        return glass
      }
      let effect = NSVisualEffectView()
      effect.material = kind == .sidebar ? .sidebar : .headerView
      effect.blendingMode = .withinWindow
      effect.state = .followsWindowActiveState
      effect.wantsLayer = true
      effect.layer?.cornerRadius = radius
      effect.layer?.masksToBounds = true
      return effect
    }
    let solid = NSBox()
    solid.boxType = .custom
    solid.fillColor = .controlBackgroundColor
    solid.borderColor = .separatorColor
    solid.borderWidth = 1
    solid.cornerRadius = radius
    return solid
  }

  private func rebuildMaterials() {
    for (id, region) in regions {
      region.material.removeFromSuperview()
      let material = makeMaterial(kind: region.kind, radius: region.radius)
      view.addSubview(material)
      regions[id]?.material = material
    }
    layoutRegions()
  }

  deinit {
    if let observer = accessibilityObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(observer)
    }
  }
}

private final class WindowBackgroundView: NSView {
  override var isFlipped: Bool { true }
  override var isOpaque: Bool { true }

  // This entire subtree is decorative. Let AppKit hit-test Flutter normally,
  // including its platform views, instead of forwarding events from the host.
  override func hitTest(_ point: NSPoint) -> NSView? { nil }

  override func draw(_ dirtyRect: NSRect) {
    NSColor.windowBackgroundColor.setFill()
    dirtyRect.fill()
  }
  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    needsDisplay = true
  }
}
