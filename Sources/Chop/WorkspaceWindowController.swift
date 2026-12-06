import AppKit
import ChopCore

@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
  let id: UUID
  let projectDirectory: String
  let workspace: WorkspaceView
  let content: WorkspaceSplitView
  let zoomView: WorkspaceZoomView
  private let visibleFrame: (NSWindow) -> NSRect?
  var pane: TerminalPaneView { workspace.focusedPane }
  var onClose: (() -> Void)?
  var onActivate: (() -> Void)?
  var onZoomRequested: ((WorkspaceZoom.Action) -> Void)?

  init(
    engine: TerminalEngine, id: UUID = UUID(), snapshot: WorkspaceSnapshot? = nil,
    projectDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    defaults: UserDefaults = .standard, zoom: WorkspaceZoom = WorkspaceZoom(),
    visibleFrame: @escaping (NSWindow) -> NSRect? = { $0.screen?.visibleFrame }
  ) {
    self.id = id
    self.projectDirectory = projectDirectory
    self.visibleFrame = visibleFrame
    workspace = WorkspaceView(
      engine: engine, snapshot: snapshot, initialDirectory: projectDirectory)
    content = workspace.installFileBrowser(defaults: defaults)
    zoomView = WorkspaceZoomView(workspace: workspace, zoom: zoom)
    let window = WorkspaceWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered,
      defer: false
    )
    window.title = "\((projectDirectory as NSString).lastPathComponent) — Chop"
    window.minSize = NSSize(width: 640, height: 400)
    window.isReleasedWhenClosed = false
    window.center()

    window.contentView = zoomView

    super.init(window: window)
    // The controller applies its own autosave name when it takes ownership of the window.
    windowFrameAutosaveName = "ChopWorkspaceWindow-\(id.uuidString)"
    window.delegate = self
    window.onZoomRequested = { [weak self] action in self?.onZoomRequested?(action) }
    content.onMinimumSizeChange = { [weak self] minimum in
      self?.updateMinimumSize(minimum)
    }
    content.refreshMinimumSize()
  }

  func applyZoom(_ zoom: WorkspaceZoom) {
    zoomView.applyZoom(zoom)
    content.refreshMinimumSize()
  }

  private func updateMinimumSize(_ logical: CGSize) {
    guard let window else { return }
    let scale = zoomView.zoom.scale
    let visible = visibleFrame(window)?.size ?? NSSize(width: 100_000, height: 100_000)
    let chrome = window.frame.height - window.contentLayoutRect.height
    let minimum = NSSize(
      width: min(visible.width, max(640, logical.width * scale)),
      height: min(max(1, visible.height - chrome), max(400, logical.height * scale)))
    window.contentMinSize = minimum
    let current = window.contentLayoutRect.size
    if current.width < minimum.width || current.height < minimum.height {
      window.setContentSize(
        NSSize(
          width: max(current.width, minimum.width), height: max(current.height, minimum.height)))
      if let visible = visibleFrame(window) {
        let frame = window.frame
        window.setFrameOrigin(
          NSPoint(
            x: max(visible.minX, min(frame.minX, visible.maxX - frame.width)),
            y: max(visible.minY, min(frame.minY, visible.maxY - frame.height))))
      }
    }
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if workspace.needsConfirmClose {
      let alert = NSAlert()
      alert.messageText = "윈도우를 닫을까요?"
      alert.informativeText = "이 윈도우에서 실행 중인 작업이 종료됩니다."
      alert.addButton(withTitle: "취소")
      alert.addButton(withTitle: "윈도우 닫기")
      guard alert.runModal() == .alertSecondButtonReturn else { return false }
    }
    workspace.closeAll()
    return true
  }

  func windowWillClose(_ notification: Notification) { onClose?() }
  func windowDidBecomeKey(_ notification: Notification) { onActivate?() }
  func windowDidChangeScreen(_ notification: Notification) { content.refreshMinimumSize() }
  func windowDidUpdate(_ notification: Notification) {
    workspace.updateFocusFromResponder(window?.firstResponder)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("Use init() to create the workspace window.")
  }
}
