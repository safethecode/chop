import AppKit

struct WorkspaceZoom: Equatable {
  enum Action { case increase, decrease, reset }
  static let minimum = 60
  static let maximum = 150
  static let levels = Array(stride(from: minimum, through: maximum, by: 10))
  let percent: Int
  var scale: CGFloat { CGFloat(percent) / 100 }
  var canIncrease: Bool { percent < Self.maximum }
  var canDecrease: Bool { percent > Self.minimum }

  init(percent: Int = 100) {
    self.percent = Self.levels.contains(percent) ? percent : 100
  }

  func changing(_ action: Action) -> Self {
    switch action {
    case .increase: Self(percent: min(Self.maximum, percent + 10))
    case .decrease: Self(percent: max(Self.minimum, percent - 10))
    case .reset: Self()
    }
  }

  static func load(from defaults: UserDefaults) -> Self {
    Self(percent: defaults.object(forKey: "workspaceZoomPercent") as? Int ?? 100)
  }

  func save(to defaults: UserDefaults) { defaults.set(percent, forKey: "workspaceZoomPercent") }

  @MainActor
  static func action(for event: NSEvent) -> Action? {
    let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
      .subtracting(.shift)
    guard modifiers == .command || modifiers == .control else { return nil }
    switch event.charactersIgnoringModifiers {
    case "+", "=": return .increase
    case "-": return .decrease
    case "0": return .reset
    default: return nil
    }
  }
}

/// Change the workspace's coordinate space so native controls and terminal layers scale together.
/// Absolute bounds avoid accumulating transforms across repeated zoom and window resize events.
@MainActor
final class WorkspaceZoomView: NSView {
  let workspace: WorkspaceView
  private(set) var zoom: WorkspaceZoom
  private var updating = false

  init(workspace: WorkspaceView, zoom: WorkspaceZoom) {
    self.workspace = workspace
    self.zoom = zoom
    super.init(frame: NSRect(x: 0, y: 0, width: 1100, height: 720))
    clipsToBounds = true
    autoresizesSubviews = false
    addSubview(workspace)
    updateViewport()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Use init(workspace:zoom:).") }

  func applyZoom(_ zoom: WorkspaceZoom) {
    guard self.zoom != zoom else { return }
    self.zoom = zoom
    updateViewport()
  }

  override func setFrameSize(_ newSize: NSSize) {
    super.setFrameSize(newSize)
    updateViewport()
  }

  private func updateViewport() {
    guard !updating, frame.width > 0, frame.height > 0 else { return }
    updating = true
    defer { updating = false }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    setBoundsSize(NSSize(width: frame.width / zoom.scale, height: frame.height / zoom.scale))
    workspace.frame = bounds
    workspace.layoutSubtreeIfNeeded()
    CATransaction.commit()
  }
}

@MainActor
final class WorkspaceWindow: NSWindow {
  var onZoomRequested: ((WorkspaceZoom.Action) -> Void)?
  private var zoomKeys: Set<UInt16> = []

  private func consumeZoom(_ event: NSEvent) -> Bool {
    guard attachedSheet == nil, NSApp.modalWindow == nil,
      let action = WorkspaceZoom.action(for: event),
      let onZoomRequested
    else { return false }
    zoomKeys.insert(event.keyCode)
    onZoomRequested(action)
    return true
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if event.type == .keyDown, consumeZoom(event) { return true }
    return super.performKeyEquivalent(with: event)
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .keyDown, consumeZoom(event) { return }
    if event.type == .keyUp, zoomKeys.remove(event.keyCode) != nil { return }
    super.sendEvent(event)
  }

  override func resignKey() {
    zoomKeys.removeAll()
    super.resignKey()
  }
}
