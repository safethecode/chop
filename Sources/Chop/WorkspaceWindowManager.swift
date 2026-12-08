import AppKit
import ChopCore

@MainActor
final class WorkspaceWindowManager {
  private let engine: TerminalEngine
  private let zoomDefaults: UserDefaults
  private(set) var zoom: WorkspaceZoom
  private let defaultsForWindow: (UUID) -> UserDefaults
  private let clearDefaultsForWindow: (UUID) -> Void
  private(set) var windows: [UUID: WorkspaceWindowController] = [:]
  private var order: [UUID] = []
  private var focusedID: UUID?
  var onChange: (() -> Void)?
  var onAppearanceChangeRequested: ((AppearanceMode) -> Void)?
  var onProjectOpened: ((String) -> Void)?
  var onMobileConnectionRequested: (() -> Void)?
  private(set) var cloneSheet: GitCloneSheet?
  private var preparingToTerminate = false

  var isCloningProject: Bool { cloneSheet?.isCloning == true }

  func prepareToTerminate() { preparingToTerminate = true }

  func requestClone() {
    guard !preparingToTerminate else { return }
    if let sheet = cloneSheet?.window {
      sheet.sheetParent?.makeKeyAndOrderFront(nil)
      sheet.makeKeyAndOrderFront(nil)
      return
    }
    let controller = active ?? open()
    guard let parent = controller.window, parent.attachedSheet == nil else { return }
    let saved = UserDefaults.standard.string(forKey: "cloneParentPath")
    let documents =
      FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
      ?? FileManager.default.homeDirectoryForCurrentUser
    let directory = saved.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? documents
    let sheet = GitCloneSheet(parentDirectory: directory)
    cloneSheet = sheet
    sheet.onFinish = { [weak self, weak controller] url in
      guard let self else { return }
      cloneSheet = nil
      guard !preparingToTerminate else { return }
      if let url {
        UserDefaults.standard.set(url.deletingLastPathComponent().path, forKey: "cloneParentPath")
        open(directory: url.path)
      } else {
        controller?.workspace.focusedPane.focus()
      }
    }
    sheet.present(for: parent)
  }

  func cancelClonesForTermination() async {
    preparingToTerminate = true
    let sheet = cloneSheet
    sheet?.cancel()
    await sheet?.waitForCompletion()
  }

  init(
    engine: TerminalEngine, zoomDefaults: UserDefaults = .standard,
    clearDefaultsForWindow: @escaping (UUID) -> Void = {
      UserDefaults.standard.removePersistentDomain(
        forName: "com.safethecode.chop.window.\($0.uuidString)")
    },
    defaultsForWindow: @escaping (UUID) -> UserDefaults = {
      UserDefaults(suiteName: "com.safethecode.chop.window.\($0.uuidString)")!
    }
  ) {
    self.engine = engine
    self.zoomDefaults = zoomDefaults
    zoom = WorkspaceZoom.load(from: zoomDefaults)
    self.defaultsForWindow = defaultsForWindow
    self.clearDefaultsForWindow = clearDefaultsForWindow
  }

  var active: WorkspaceWindowController? {
    for candidate in [NSApp.keyWindow, NSApp.mainWindow] {
      if let candidate, let controller = windows.values.first(where: { $0.window === candidate }) {
        return controller
      }
    }
    return focusedID.flatMap { windows[$0] } ?? order.last.flatMap { windows[$0] }
  }

  var needsConfirmClose: Bool { windows.values.contains { $0.workspace.needsConfirmClose } }

  @discardableResult
  func open(
    directory: String? = nil, snapshot: WorkspaceWindowSnapshot? = nil,
    legacyDefaults: UserDefaults? = nil, fileBrowser: ProjectFileBrowserSettings? = nil,
    recordVisit: Bool = true
  ) -> WorkspaceWindowController {
    let id = snapshot?.id ?? UUID()
    if let existing = windows[id] {
      activate(id)
      return existing
    }
    let path =
      snapshot?.projectDirectory ?? directory
      ?? FileManager.default.homeDirectoryForCurrentUser.path
    let defaults = defaultsForWindow(id)
    if let legacyDefaults {
      for key in ["fileTreeRootPath", "fileTreeVisible", "fileTreeWidth"] {
        if let value = legacyDefaults.object(forKey: key) { defaults.set(value, forKey: key) }
      }
    } else if defaults.object(forKey: "fileTreeRootPath") == nil {
      defaults.set(path, forKey: "fileTreeRootPath")
    }
    if let fileBrowser {
      defaults.set(fileBrowser.directory, forKey: "fileTreeRootPath")
      defaults.set(fileBrowser.isVisible, forKey: "fileTreeVisible")
      defaults.set(fileBrowser.width, forKey: "fileTreeWidth")
    }
    let controller = WorkspaceWindowController(
      engine: engine, id: id, snapshot: snapshot?.workspace, projectDirectory: path,
      name: snapshot?.name, defaults: defaults, zoom: zoom)
    controller.onZoomRequested = { [weak self] action in self?.changeZoom(action) }
    let previous = active?.window
    windows[id] = controller
    order.append(id)
    controller.workspace.onChange = { [weak self] in self?.onChange?() }
    controller.onNameChange = { [weak self] in self?.onChange?() }
    controller.workspace.onAppearanceChangeRequested = { [weak self] mode in
      self?.onAppearanceChangeRequested?(mode)
    }
    controller.workspace.onCloneRequested = { [weak self] in self?.requestClone() }
    controller.workspace.onMobileConnectionRequested = { [weak self] in
      self?.onMobileConnectionRequested?()
    }
    controller.onActivate = { [weak self] in
      self?.focusedID = id
      self?.onChange?()
    }
    controller.onClose = { [weak self] in self?.remove(id) }
    if let frame = previous?.frame {
      controller.window?.cascadeTopLeft(from: NSPoint(x: frame.minX + 24, y: frame.maxY - 24))
    }
    activate(id)
    controller.workspace.layoutSubtreeIfNeeded()
    controller.workspace.startRestoredTerminals()
    if recordVisit { onProjectOpened?(path) }
    onChange?()
    return controller
  }

  @discardableResult
  func open(configuration: ProjectConfiguration) -> WorkspaceWindowController {
    open(
      snapshot: WorkspaceWindowSnapshot(
        id: UUID(), projectDirectory: configuration.projectDirectory,
        workspace: configuration.workspace), fileBrowser: configuration.fileBrowser)
  }

  func activate(_ id: UUID) {
    guard let controller = windows[id] else { return }
    focusedID = id
    controller.showWindow(nil)
    if controller.window?.isMiniaturized == true { controller.window?.deminiaturize(nil) }
    controller.window?.makeKeyAndOrderFront(nil)
  }

  func changeZoom(_ action: WorkspaceZoom.Action) {
    let next = zoom.changing(action)
    guard next != zoom else { return }
    zoom = next
    zoom.save(to: zoomDefaults)
    for controller in windows.values { controller.applyZoom(zoom) }
  }

  private func remove(_ id: UUID) {
    guard let controller = windows.removeValue(forKey: id) else { return }
    order.removeAll { $0 == id }
    if focusedID == id { focusedID = order.last }
    clearDefaultsForWindow(id)
    let name = controller.windowFrameAutosaveName
    controller.windowFrameAutosaveName = ""
    NSWindow.removeFrame(usingName: name)
    onChange?()
  }

  func snapshot() -> ApplicationSnapshot {
    ApplicationSnapshot(
      windows: order.compactMap { id in
        guard let controller = windows[id] else { return nil }
        return WorkspaceWindowSnapshot(
          id: id, projectDirectory: controller.projectDirectory,
          workspace: controller.workspace.snapshot(), name: controller.name)
      }, focusedWindowID: active?.id)
  }

  func mobileTerminals() -> [MobileTerminal] {
    order.flatMap { windowID -> [MobileTerminal] in
      guard let controller = windows[windowID] else { return [] }
      return controller.workspace.layout.paneIDs.compactMap { id in
        guard let pane = controller.workspace.panes[id], let terminal = pane.terminal,
          terminal.surface != nil, terminal.childPID > 0
        else { return nil }
        let status = terminal.programStatus
        func clean(_ text: String, limit: Int = 512) -> String {
          String(
            String(
              text.unicodeScalars.filter {
                !CharacterSet.controlCharacters.contains($0)
                  && $0.properties.generalCategory != .format
              }
            ).prefix(limit))
        }
        return MobileTerminal(
          id: terminal.activityID,
          project: clean((controller.projectDirectory as NSString).lastPathComponent),
          projectDirectory: clean(controller.projectDirectory, limit: 4096), name: clean(pane.name),
          directory: clean(terminal.workingDirectory, limit: 4096),
          title: clean(terminal.terminalTitle),
          state: status?.state.rawValue ?? "running", status: status?.statusLabel ?? "실행 중",
          detail: clean(status?.message ?? status?.title ?? ""))
      }
    }
  }

  func mobileTerminal(_ id: UUID) -> TerminalView? {
    windows.values.lazy.flatMap { $0.workspace.panes.values }.compactMap(\.terminal)
      .first { $0.activityID == id && $0.surface != nil }
  }

  func applyAppearance(_ mode: AppearanceMode) {
    for controller in windows.values { controller.workspace.applyAppearance(mode) }
  }

  func shutdown() {
    preparingToTerminate = true
    cloneSheet?.onFinish = nil
    cloneSheet?.cancel()
    cloneSheet = nil
    onChange = nil
    for controller in windows.values {
      controller.onClose = nil
      controller.onActivate = nil
      controller.workspace.closeAll()
      controller.window?.delegate = nil
      controller.window?.close()
    }
    windows.removeAll()
    order.removeAll()
    focusedID = nil
  }
}
