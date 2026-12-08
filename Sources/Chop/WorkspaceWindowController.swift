import AppKit
import ChopCore

@MainActor
final class WorkspaceWindowController: NSWindowController, NSWindowDelegate {
  let id: UUID
  let projectDirectory: String
  private(set) var name: String?
  var displayName: String { name ?? (projectDirectory as NSString).lastPathComponent }
  let workspace: WorkspaceView
  let content: WorkspaceSplitView
  let zoomView: WorkspaceZoomView
  private let visibleFrame: (NSWindow) -> NSRect?
  var pane: TerminalPaneView { workspace.focusedPane }
  var onClose: (() -> Void)?
  var onActivate: (() -> Void)?
  var onZoomRequested: ((WorkspaceZoom.Action) -> Void)?
  var onNameChange: (() -> Void)?

  init(
    engine: TerminalEngine, id: UUID = UUID(), snapshot: WorkspaceSnapshot? = nil,
    projectDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
    name: String? = nil,
    defaults: UserDefaults = .standard, zoom: WorkspaceZoom = WorkspaceZoom(),
    visibleFrame: @escaping (NSWindow) -> NSRect? = { $0.screen?.visibleFrame }
  ) {
    self.id = id
    self.projectDirectory = projectDirectory
    self.name = name.flatMap { WorkspaceWindowSnapshot.isValidName($0) ? $0 : nil }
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
    window.minSize = NSSize(width: 640, height: 400)
    window.isReleasedWhenClosed = false
    window.center()

    window.contentView = zoomView

    super.init(window: window)
    // The controller applies its own autosave name when it takes ownership of the window.
    windowFrameAutosaveName = "ChopWorkspaceWindow-\(id.uuidString)"
    window.delegate = self
    updateTitle()
    window.onZoomRequested = { [weak self] action in self?.onZoomRequested?(action) }
    content.onMinimumSizeChange = { [weak self] minimum in
      self?.updateMinimumSize(minimum)
    }
    content.refreshMinimumSize()
  }

  @discardableResult
  func rename(to value: String) -> Bool {
    guard
      !value.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
      })
    else { return false }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.isEmpty || WorkspaceWindowSnapshot.isValidName(trimmed) else { return false }
    let next = trimmed.isEmpty ? nil : trimmed
    guard name != next else { return true }
    name = next
    updateTitle()
    onNameChange?()
    return true
  }

  private func updateTitle() {
    guard let window else { return }
    window.title = "\(displayName) — Chop"
    NSApp.changeWindowsItem(window, title: window.title, filename: false)
  }

  func requestRename() {
    guard let window, window.attachedSheet == nil, NSApp.modalWindow == nil else { return }
    let responder = window.firstResponder
    let field = InsetTextField(string: name ?? "")
    field.placeholderString = (projectDirectory as NSString).lastPathComponent
    field.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
    field.font = ChopStyle.font
    field.setAccessibilityLabel("윈도우 이름")
    let alert = NSAlert()
    alert.window.appearance = window.appearance
    alert.messageText = "윈도우 이름 바꾸기"
    alert.informativeText = "최대 64자로 입력해 주세요. 비우면 폴더 이름을 사용해요."
    alert.accessoryView = field
    alert.addButton(withTitle: "취소")
    alert.addButton(withTitle: "변경")
    alert.buttons[0].keyEquivalent = "\u{1b}"
    alert.buttons[1].keyEquivalent = "\r"
    alert.window.initialFirstResponder = field
    while alert.runModal() == .alertSecondButtonReturn {
      if rename(to: field.stringValue) { break }
      alert.informativeText = "이름을 줄바꿈 없이 64자 이내로 입력해 주세요."
    }
    window.makeFirstResponder(responder)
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
