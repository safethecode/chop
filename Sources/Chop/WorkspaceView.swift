import AppKit
import ChopCore
import QuartzCore

@MainActor
final class WorkspaceView: NSView {
  let engine: TerminalEngine
  private(set) var layout: LayoutNode
  private(set) var panes: [UUID: TerminalPaneView] = [:]
  private(set) var focusedID: UUID
  private(set) var maximizedID: UUID?
  private(set) var isTabbed = false
  private var tabBar: TerminalTabBar?
  var displayMinimumSize: CGSize {
    let minimum = canvasDisplayMinimumSize
    return CGSize(width: minimum.width + TerminalAreaView.railWidth, height: minimum.height)
  }
  private var canvasDisplayMinimumSize: CGSize {
    if isTabbed {
      return CGSize(
        width: LayoutNode.paneMinimum.width,
        height: LayoutNode.paneMinimum.height + ChopStyle.headerHeight)
    }
    let minimum = layout.minimumSize
    return CGSize(
      width: min(minimum.width, LayoutNode.paneMinimum.width * 2 + LayoutNode.divider),
      height: min(minimum.height, LayoutNode.paneMinimum.height * 2 + LayoutNode.divider))
  }
  var focusedPane: TerminalPaneView { panes[focusedID]! }
  var needsConfirmClose: Bool { panes.values.contains { $0.needsConfirmClose } }
  var onChange: (() -> Void)?
  var onMinimumSizeChange: ((CGSize) -> Void)?
  var onMissingDirectories: (([String]) -> Void)?
  var onAppearanceChangeRequested: ((AppearanceMode) -> Void)?
  var onFileTreeToggleRequested: (() -> Void)?
  var onCloneRequested: (() -> Void)?
  var onMobileConnectionRequested: (() -> Void)?
  private var nextName = 1
  private let canvas = TerminalCanvasView()
  private lazy var canvasScroll = TerminalCanvasScrollView(canvas: canvas)
  private lazy var terminalArea = TerminalAreaView(
    canvas: canvasScroll, target: self, action: #selector(addTerminal))
  private let bodyHost = NSView()
  private(set) var fileSplit: WorkspaceSplitView?
  private var root: NSView?
  private let presets = NSSegmentedControl()
  private let editButton = NSButton(title: "레이아웃 편집", target: nil, action: nil)
  private lazy var appearanceButton = ChopStyle.iconButton(
    "moon", label: "다크 모드로 전환", target: self, action: #selector(toggleAppearance))
  private lazy var fileTreeButton = ChopStyle.iconButton(
    "sidebar.right", label: "파일 트리 보기", target: self, action: #selector(toggleFileTree))
  private lazy var mobileButton = ChopStyle.iconButton(
    "iphone", label: "모바일 연결", target: self, action: #selector(openMobileConnection))
  private(set) var isEditing = false
  private var restoredRunningIDs: [UUID] = []
  private var restoredWebPanes: [(id: UUID, url: URL?)] = []
  private let dragGroupID = UUID()
  private var pendingCodexPaneID: UUID?
  private let codexCommand: (String, CodexResume.Mode) throws -> String

  init(
    engine: TerminalEngine, snapshot: WorkspaceSnapshot? = nil, initialDirectory: String? = nil,
    codexCommand: @escaping (String, CodexResume.Mode) throws -> String = { directory, mode in
      try CodexResume.command(
        directory: directory, mode: mode,
        launcher: Bundle.main.resourceURL?.appendingPathComponent("codex-resume.sh").path ?? "")
    }
  ) {
    self.engine = engine
    self.codexCommand = codexCommand
    let valid = snapshot.flatMap { (try? $0.validate()) != nil ? $0 : nil }
    var ids = valid?.layout.paneIDs ?? (0..<4).map { _ in UUID() }
    // Upgrade the old blank single-pane start while retaining its name and cwd.
    let useDefaultGrid =
      valid == nil
      || (valid?.panes.count == 1 && valid?.panes.first?.wasRunning == false
        && valid?.panes.first?.contentKind != .web
        && valid?.tabbed != true)
    if useDefaultGrid {
      while ids.count < 4 { ids.append(UUID()) }
      layout = .preset(.grid, ids: ids)
    } else {
      layout = valid!.layout
    }
    isTabbed = !useDefaultGrid && valid?.tabbed == true
    focusedID = valid?.focusedID ?? ids[0]
    super.init(frame: .zero)
    wantsLayer = true
    applyAppearance(engine.appearanceMode)
    configureToolbar()
    terminalArea.applyAppearance(engine.appearanceMode)
    terminalArea.onCloneRequested = { [weak self] in self?.onCloneRequested?() }
    terminalArea.onWebRequested = { [weak self] in self?.addWebPage() }
    for id in ids {
      let saved = valid?.panes.first { $0.id == id }
      addPane(id, directory: saved?.workingDirectory ?? initialDirectory, name: saved?.name)
      panes[id]?.unresolvedDirectory = saved?.unresolvedDirectory
      if saved?.contentKind == .web {
        restoredWebPanes.append((id, saved?.webURL.flatMap(WebAddress.parse)))
      } else if saved?.wasRunning == true {
        restoredRunningIDs.append(id)
      }
    }
    rebuild()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Use init(engine:).") }

  func applyAppearance(_ mode: AppearanceMode) {
    engine.applyAppearance(mode)
    appearance = mode.appearance
    layer?.backgroundColor = mode.background.cgColor
    // Hidden panes are retained in this dictionary during zoom.
    for pane in panes.values { pane.applyAppearance() }
    fileSplit?.applyAppearance(mode)
    tabBar?.applyAppearance(mode)
    // Initial appearance is applied before the canvas/rail have been installed.
    if root != nil { terminalArea.applyAppearance(mode) }
    updateAppearanceButton()
  }

  @objc private func toggleAppearance() {
    onAppearanceChangeRequested?(engine.appearanceMode == .light ? .dark : .light)
  }

  @objc private func openMobileConnection() { onMobileConnectionRequested?() }

  private func updateAppearanceButton() {
    let isLight = engine.appearanceMode == .light
    let label = isLight ? "다크 모드로 전환" : "라이트 모드로 전환"
    appearanceButton.image = NSImage(
      systemSymbolName: isLight ? "moon" : "sun.max", accessibilityDescription: label)
    appearanceButton.toolTip = label
    appearanceButton.setAccessibilityLabel(label)
  }

  func setFileTreeVisible(_ visible: Bool) {
    terminalArea.setFileTreeVisible(visible)
    let label = visible ? "파일 트리 숨기기" : "파일 트리 보기"
    fileTreeButton.toolTip = label
    fileTreeButton.setAccessibilityLabel(label)
    fileTreeButton.state = visible ? .on : .off
  }

  @objc private func toggleFileTree() { onFileTreeToggleRequested?() }

  /// File browsing shares the canvas level; the global toolbar remains above both regions.
  @discardableResult
  func installFileBrowser(defaults: UserDefaults = .standard) -> WorkspaceSplitView {
    if let fileSplit { return fileSplit }
    terminalArea.removeFromSuperview()
    let split = WorkspaceSplitView(workspace: self, canvas: terminalArea, defaults: defaults)
    fileSplit = split
    bodyHost.addSubview(split)
    split.frame = bodyHost.bounds
    split.autoresizingMask = [.width, .height]
    return split
  }

  private func addPane(_ id: UUID, directory: String? = nil, name: String? = nil) {
    while panes.values.contains(where: { $0.name == "터미널 \(nextName)" }) { nextName += 1 }
    let pane = TerminalPaneView(
      engine: engine, id: id, name: name ?? "터미널 \(nextName)", workspaceID: dragGroupID,
      workingDirectory: directory ?? FileManager.default.homeDirectoryForCurrentUser.path)
    nextName += 1
    pane.onFocus = { [weak self] in self?.didFocus(id) }
    pane.onChange = { [weak self] in
      self?.refreshControls()
      self?.onChange?()
    }
    pane.onLocalServersChange = { [weak self] in self?.refreshControls() }
    pane.onActivityChange = { [weak self] in self?.refreshControls() }
    pane.onWebPreviewRequested = { [weak self] url in self?.openWebPreview(url) }
    pane.onCodexResumeRequested = { [weak self] mode in
      self?.requestCodexResume(mode, from: id)
    }
    pane.onSplitRequested = { [weak self] axis in self?.split(id, axis: axis) }
    pane.canSplit = { [weak self] axis in self?.canSplit(id, axis: axis) ?? false }
    pane.onRemoveRequested = { [weak self] in self?.removeEmptyPane(id) }
    pane.onZoomRequested = { [weak self] in self?.toggleZoom(id) }
    pane.onRenameRequested = { [weak self] in self?.requestRename(id) }
    pane.onDirectoryFallback = { [weak self] path in self?.reportMissingDirectories([path]) }
    pane.canMovePane = { [weak self] source in self?.canSwapPanes(source, with: id) ?? false }
    pane.onMoveRequested = { [weak self] source, previewFrame in
      self?.swapPanes(source, with: id, previewFrame: previewFrame) ?? false
    }
    pane.onDragEnded = { [weak self] in
      guard let self else { return }
      for pane in panes.values {
        pane.clearDropHighlight()
        pane.alphaValue = 1
      }
    }
    pane.isEditing = isEditing
    panes[id] = pane
  }

  @discardableResult
  func applyPreset(_ preset: LayoutPreset) -> Bool {
    if preset == .single {
      isTabbed = true
      maximizedID = nil
      rebuild()
      return true
    }
    isTabbed = false
    maximizedID = nil
    var ids = layout.paneIDs
    while ids.count < preset.defaultPaneCount {
      let id = UUID()
      ids.append(id)
      addPane(id)
    }
    layout = .preset(preset, ids: ids)
    rebuild()
    return true
  }

  func split(_ id: UUID, axis: SplitAxis) {
    guard let source = panes[id], canSplit(id, axis: axis) else { return }
    let newID = UUID()
    let proposed = layout.splitting(id, axis: axis, adding: newID)
    addPane(newID, directory: source.workingDirectory)
    layout = proposed
    isTabbed = false
    maximizedID = nil
    focusedID = newID
    rebuild()
    panes[newID]?.openTerminal()
  }

  func canSplit(_ id: UUID, axis _: SplitAxis) -> Bool {
    panes[id] != nil && layout.paneIDs.count < 16
  }

  var canAddTerminal: Bool {
    panes.values.contains { !$0.isRunning } || panes.count < 16
  }

  @objc func addTerminal() {
    prepareContentPane()?.openTerminal()
  }

  var canResumeCodex: Bool {
    pendingCodexPaneID == nil && focusedPane.browser == nil
      && (focusedPane.canResumeCodexInPlace || canAddTerminal)
  }

  func requestCodexResume(_ mode: CodexResume.Mode, from id: UUID? = nil) {
    Task { [weak self] in
      guard let self else { return }
      do {
        try await resumeCodex(mode, from: id)
      } catch is CancellationError {
        return
      } catch {
        guard window != nil else { return }
        let alert = NSAlert()
        alert.messageText = "Codex를 이어갈 수 없어요"
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "확인")
        alert.runModal()
      }
    }
  }

  func resumeCodex(_ mode: CodexResume.Mode, from id: UUID? = nil) async throws {
    if let pendingCodexPaneID {
      activatePane(pendingCodexPaneID)
      return
    }
    guard let source = panes[id ?? focusedID], source.browser == nil else {
      throw CodexResume.Failure.webPane
    }
    let directory =
      source.unresolvedDirectory ?? source.terminal?.workingDirectory ?? source.workingDirectory
    let command = try codexCommand(directory, mode)
    let target: TerminalPaneView
    if source.canResumeCodexInPlace {
      target = source
    } else {
      guard let empty = prepareContentPane() else { throw CodexResume.Failure.noSpace }
      target = empty
    }
    pendingCodexPaneID = target.id
    defer { pendingCodexPaneID = nil }
    if target.terminal == nil {
      target.workingDirectory = directory
      if target !== source { target.unresolvedDirectory = nil }
    }
    activatePane(target.id)
    try await target.openCodex(command: command)
  }

  @objc func addWebPage() { openWebPreview(nil) }

  func openWebPreview(_ url: URL?) {
    let normalized = url.flatMap { WebAddress.parse($0.absoluteString) }
    guard url == nil || normalized != nil else { return }
    if let normalized,
      let existing = panes.values.first(where: { $0.browser?.url == normalized })
    {
      focusedID = existing.id
      maximizedID = nil
      rebuild()
      existing.focus()
      return
    }
    guard let pane = prepareContentPane() else {
      let alert = NSAlert()
      alert.messageText = "웹사이트를 열 칸이 없어요"
      alert.informativeText = "칸은 최대 16개까지 열 수 있어요. 사용하지 않는 칸을 닫아 주세요."
      alert.addButton(withTitle: "확인")
      alert.runModal()
      return
    }
    var number = 1
    while panes.values.contains(where: { $0.name == "웹 \(number)" }) { number += 1 }
    pane.name = "웹 \(number)"
    pane.openWebPage(normalized)
  }

  private func prepareContentPane() -> TerminalPaneView? {
    if let empty = layout.paneIDs.first(where: { panes[$0]?.isRunning == false }) {
      focusedID = empty
      maximizedID = nil
      rebuild()
      return focusedPane
    }
    guard panes.count < 16 else { return nil }
    let ids = (0..<(isTabbed ? 1 : min(2, 16 - panes.count))).map { _ in UUID() }
    let directory = focusedPane.workingDirectory
    for id in ids { addPane(id, directory: directory) }
    if isTabbed, let last = layout.paneIDs.last {
      layout = layout.splitting(last, axis: .horizontal, adding: ids[0])
    } else {
      layout = layout.appendingRow(ids)
    }
    focusedID = ids[0]
    maximizedID = nil
    rebuild()
    return focusedPane
  }

  @objc func splitRight() { split(focusedID, axis: .horizontal) }
  @objc func splitDown() { split(focusedID, axis: .vertical) }

  func canSwapPanes(_ source: UUID, with destination: UUID) -> Bool {
    isEditing && !isTabbed && maximizedID == nil && source != destination
      && panes[source] != nil && panes[destination] != nil
  }

  @discardableResult
  func swapPanes(_ source: UUID, with destination: UUID, previewFrame: NSRect? = nil) -> Bool {
    guard canSwapPanes(source, with: destination) else { return false }
    var previousFrames: [UUID: NSRect] = [:]
    for id in [source, destination] {
      guard let pane = panes[id], let parent = pane.superview else { continue }
      previousFrames[id] = parent.convert(pane.layer?.presentation()?.frame ?? pane.frame, to: nil)
      pane.layer?.removeAnimation(forKey: "pane-reorder")
      pane.alphaValue = 1
    }
    if let previewFrame { previousFrames[source] = previewFrame }
    layout = layout.swapping(source, with: destination)
    focusedID = source
    rebuild()
    animateReorder(from: previousFrames)
    return true
  }

  private func animateReorder(from previousFrames: [UUID: NSRect]) {
    guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
    for (id, previous) in previousFrames {
      guard let pane = panes[id], let parent = pane.superview,
        pane.bounds.width > 0, pane.bounds.height > 0
      else { continue }
      let old = parent.convert(previous, from: nil)
      let translation = CATransform3DMakeTranslation(
        old.midX - pane.frame.midX, old.midY - pane.frame.midY, 0)
      let animation = CABasicAnimation(keyPath: "transform")
      animation.fromValue = NSValue(
        caTransform3D: CATransform3DScale(
          translation, old.width / pane.bounds.width, old.height / pane.bounds.height, 1))
      animation.toValue = NSValue(caTransform3D: CATransform3DIdentity)
      animation.duration = 0.18
      animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
      pane.layer?.add(animation, forKey: "pane-reorder")
    }
  }

  func canSwapFocusedPane(_ direction: FocusDirection) -> Bool {
    guard let other = layout.neighbor(of: focusedID, toward: direction, in: canvas.bounds) else {
      return false
    }
    return canSwapPanes(focusedID, with: other)
  }

  func swapFocusedPane(_ direction: FocusDirection) {
    guard let other = layout.neighbor(of: focusedID, toward: direction, in: canvas.bounds) else {
      return
    }
    swapPanes(focusedID, with: other)
  }

  @objc func toggleEditing() {
    if maximizedID != nil {
      maximizedID = nil
      rebuild()
    }
    isEditing.toggle()
    for pane in panes.values { pane.isEditing = isEditing }
    refreshControls()
  }

  func closeAll() {
    for pane in panes.values { pane.closeTerminal() }
  }

  func snapshot() -> WorkspaceSnapshot {
    WorkspaceSnapshot(
      layout: layout,
      panes: layout.paneIDs.compactMap { id in
        guard let pane = panes[id] else { return nil }
        return PaneSnapshot(
          id: id, name: pane.name, workingDirectory: pane.workingDirectory,
          wasRunning: pane.terminal != nil, contentKind: pane.browser != nil ? .web : nil,
          webURL: pane.browser?.url?.absoluteString, unresolvedDirectory: pane.unresolvedDirectory)
      }, focusedID: focusedID, tabbed: isTabbed ? true : nil)
  }

  func startRestoredTerminals() {
    var ids = restoredRunningIDs
    restoredRunningIDs.removeAll()
    var selected = focusedID
    let webPanes = restoredWebPanes
    restoredWebPanes.removeAll()
    for saved in webPanes { panes[saved.id]?.openWebPage(saved.url) }
    // A newly opened workspace is immediately usable, including an all-empty save.
    if ids.isEmpty, !panes.values.contains(where: { $0.isRunning }),
      let first = layout.paneIDs.first
    {
      ids = [first]
      selected = first
    }
    let missing = layout.paneIDs.compactMap { panes[$0]?.resolveWorkingDirectory() }
    if !missing.isEmpty { reportMissingDirectories(missing) }
    for id in ids { panes[id]?.openTerminal() }
    panes[selected]?.focus()
  }

  private func reportMissingDirectories(_ paths: [String]) {
    if let onMissingDirectories {
      onMissingDirectories(paths)
      return
    }
    let alert = NSAlert()
    alert.messageText = "이전 작업 폴더를 열 수 없어요"
    alert.informativeText =
      "해당 칸은 홈 폴더에서 엽니다.\n\n" + Array(Set(paths)).sorted().joined(separator: "\n")
    alert.addButton(withTitle: "확인")
    alert.runModal()
  }

  func refreshMinimumSize() { onMinimumSizeChange?(displayMinimumSize) }

  private func didFocus(_ id: UUID) {
    guard panes[id] != nil else { return }
    if isTabbed, id != focusedID {
      selectTab(id)
      return
    }
    focusedID = id
    revealFocusedPane()
    onChange?()
  }

  func updateFocusFromResponder(_ responder: NSResponder?) {
    guard let view = responder as? NSView,
      let pane = panes.values.first(where: { view.isDescendant(of: $0) }), pane.id != focusedID
    else { return }
    didFocus(pane.id)
  }

  private func revealFocusedPane() {
    guard !isTabbed, focusedPane.superview != nil else { return }
    canvasScroll.updateDocumentSize()
    canvasScroll.layoutSubtreeIfNeeded()
    canvas.scrollToVisible(focusedPane.convert(focusedPane.bounds, to: canvas))
  }

  func moveFocus(_ direction: FocusDirection) {
    if isTabbed {
      let ids = layout.paneIDs
      guard let index = ids.firstIndex(of: focusedID) else { return }
      let next = index + (direction == .left || direction == .up ? -1 : 1)
      if ids.indices.contains(next) { selectTab(ids[next]) }
      return
    }
    guard let id = layout.neighbor(of: focusedID, toward: direction, in: canvas.bounds) else {
      return
    }
    focusedID = id
    if maximizedID != nil {
      maximizedID = id
      rebuild()
    }
    focusedPane.focus()
  }

  func toggleZoom(_ id: UUID? = nil) {
    let target = id ?? focusedID
    guard !isTabbed, panes[target] != nil, layout.paneIDs.count > 1 else { return }
    maximizedID = maximizedID == target ? nil : target
    focusedID = target
    rebuild()
  }

  func removeEmptyPane(_ id: UUID) {
    guard let pane = panes[id], !pane.isRunning, layout.paneIDs.count > 1,
      let replacement = layout.removing(id)
    else { return }
    pane.removeFromSuperview()
    panes.removeValue(forKey: id)
    layout = replacement
    if maximizedID == id { maximizedID = nil }
    if focusedID == id { focusedID = replacement.paneIDs[0] }
    rebuild()
  }

  @discardableResult
  func renameFocused(to name: String) -> Bool {
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 64,
      !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { return false }
    focusedPane.name = trimmed
    return true
  }

  @objc func requestRename() {
    let field = InsetTextField(string: focusedPane.name)
    field.frame = NSRect(x: 0, y: 0, width: 300, height: 28)
    field.font = ChopStyle.font
    field.setAccessibilityLabel("칸 이름")
    let alert = NSAlert()
    alert.messageText = "칸 이름 바꾸기"
    alert.informativeText = "최대 64자로 입력해 주세요."
    alert.accessoryView = field
    alert.addButton(withTitle: "취소")
    alert.addButton(withTitle: "변경")
    alert.buttons[0].keyEquivalent = "\u{1b}"
    alert.buttons[1].keyEquivalent = "\r"
    alert.window.initialFirstResponder = field
    while alert.runModal() == .alertSecondButtonReturn {
      if renameFocused(to: field.stringValue) { break }
      alert.informativeText = "이름을 줄바꿈 없이 1~64자로 입력해 주세요."
    }
    focusedPane.focus()
  }

  func requestRename(_ id: UUID) {
    guard let pane = panes[id] else { return }
    if isTabbed { selectTab(id) }
    pane.focus()
    requestRename()
  }

  private func rebuild() {
    // Reparent existing pane objects; their Ghostty surfaces and PTYs remain alive.
    for pane in panes.values { pane.removeFromSuperview() }
    root?.removeFromSuperview()
    func makeView(_ node: LayoutNode) -> NSView {
      switch node {
      case .pane(let id): return panes[id]!
      case .split(let id, let axis, let ratio, let first, let second):
        let split = LayoutSplitView(
          id: id, axis: axis, ratio: ratio,
          first: makeView(first), second: makeView(second),
          firstMinimum: first.minimumSize, secondMinimum: second.minimumSize)
        split.onRatioChange = { [weak self] id, ratio in
          guard let self else { return }
          self.layout = self.layout.updatingRatio(id, to: ratio)
          self.onChange?()
        }
        return split
      }
    }
    for pane in panes.values {
      pane.canRemove = panes.count > 1
      pane.showsHeader = !isTabbed
      pane.canZoom = panes.count > 1 && !isTabbed
      pane.isZoomed = maximizedID == pane.id
    }
    tabBar = nil
    let view: NSView
    if isTabbed {
      let bar = TerminalTabBar(
        panes: layout.paneIDs.compactMap { panes[$0] }, selectedID: focusedID,
        mode: engine.appearanceMode,
        onSelect: { [weak self] in self?.selectTab($0) }, onAdd: { [weak self] in self?.addTab() },
        onClose: { [weak self] in self?.requestCloseFocused() },
        onRename: { [weak self] in self?.requestRename($0) },
        onPreview: { [weak self] in self?.openWebPreview($0) })
      tabBar = bar
      view = TerminalTabContentView(tabBar: bar, pane: focusedPane)
    } else {
      for pane in panes.values { pane.translatesAutoresizingMaskIntoConstraints = true }
      view = makeView(maximizedID.map { .pane($0) } ?? layout)
    }
    canvas.addSubview(view)
    view.frame = canvas.bounds
    view.autoresizingMask = [.width, .height]
    root = view
    canvasScroll.minimumDocumentSize =
      isTabbed
      ? canvasDisplayMinimumSize : maximizedID != nil ? LayoutNode.paneMinimum : layout.minimumSize
    onMinimumSizeChange?(displayMinimumSize)
    layoutSubtreeIfNeeded()
    focusedPane.focus()
    for pane in panes.values {
      pane.terminal?.setVisible(
        isTabbed ? focusedID == pane.id : maximizedID == nil || maximizedID == pane.id)
    }
    refreshControls()
    tabBar?.revealSelection(focusedID)
    onChange?()
  }

  func selectTab(_ id: UUID) {
    guard isTabbed, panes[id] != nil, id != focusedID else { return }
    focusedID = id
    rebuild()
  }

  func activatePane(_ id: UUID) {
    guard let pane = panes[id] else { return }
    if isTabbed { selectTab(id) }
    if let maximizedID, maximizedID != id {
      self.maximizedID = id
      rebuild()
    }
    pane.focus()
  }

  func requestCloseFocused() {
    let id = focusedID
    focusedPane.requestClose()
    if isTabbed, panes[id]?.isRunning == false { removeEmptyPane(id) }
  }

  func addTab() {
    guard isTabbed, panes.count < 16, let last = layout.paneIDs.last else { return }
    let id = UUID()
    addPane(id, directory: focusedPane.workingDirectory)
    layout = layout.splitting(last, axis: .horizontal, adding: id)
    focusedID = id
    rebuild()
    focusedPane.openTerminal()
  }

  private func configureToolbar() {
    bodyHost.clipsToBounds = true
    presets.target = self
    presets.font = ChopStyle.font
    presets.action = #selector(selectPreset(_:))
    presets.setAccessibilityLabel("레이아웃 프리셋")
    presets.trackingMode = .selectOne
    presets.segmentCount = LayoutPreset.allCases.count
    for (preset, symbol, label) in [
      (LayoutPreset.single, "rectangle", "탭으로 보기"),
      (.columns, "rectangle.split.2x1", "좌우로 나란히"),
      (.rows, "rectangle.split.1x2", "상하로 나란히"),
      (.grid, "rectangle.split.2x2", "격자로 보기"),
    ] {
      let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)!
        .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))!
      presets.setImage(image, forSegment: preset.rawValue)
      presets.setToolTip(label, forSegment: preset.rawValue)
      presets.setWidth(32, forSegment: preset.rawValue)
    }
    editButton.target = self
    editButton.action = #selector(toggleEditing)
    editButton.setButtonType(.pushOnPushOff)
    editButton.bezelStyle = .rounded
    editButton.font = ChopStyle.font
    let spacer = NSView()
    fileTreeButton.setButtonType(.pushOnPushOff)
    let toolbar = NSStackView(views: [
      presets, spacer, editButton, mobileButton, fileTreeButton, appearanceButton,
    ])
    toolbar.orientation = .horizontal
    toolbar.distribution = .fill
    toolbar.spacing = 12
    toolbar.alignment = .centerY
    for view in [toolbar, bodyHost] {
      addSubview(view)
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    bodyHost.addSubview(terminalArea)
    terminalArea.frame = bodyHost.bounds
    terminalArea.autoresizingMask = [.width, .height]
    NSLayoutConstraint.activate([
      toolbar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
      toolbar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
      toolbar.topAnchor.constraint(equalTo: topAnchor),
      toolbar.heightAnchor.constraint(equalToConstant: 48),
      bodyHost.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
      bodyHost.leadingAnchor.constraint(equalTo: leadingAnchor),
      bodyHost.trailingAnchor.constraint(equalTo: trailingAnchor),
      bodyHost.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @objc private func selectPreset(_ sender: NSSegmentedControl) {
    guard let preset = LayoutPreset(rawValue: sender.selectedSegment) else { return }
    applyPreset(preset)
  }

  private func refreshControls() {
    for preset in LayoutPreset.allCases {
      presets.setEnabled(
        true, forSegment: preset.rawValue)
    }
    presets.selectedSegment = -1
    // Selection is derived from structure, not just pane count (free splits can have any shape).
    for preset in LayoutPreset.allCases where matchesPreset(preset) {
      presets.selectedSegment = preset.rawValue
    }
    tabBar?.update(panes: layout.paneIDs.compactMap { panes[$0] }, selectedID: focusedID)
    terminalArea.addButton.isEnabled = canAddTerminal
    terminalArea.webButton.isEnabled = canAddTerminal
    terminalArea.addButton.toolTip =
      canAddTerminal ? "터미널 추가 (⌘T)" : "칸은 최대 16개까지 열 수 있어요"
    terminalArea.webButton.toolTip =
      canAddTerminal ? "새 칸에서 웹사이트 열기 (⌘⇧B)" : "칸은 최대 16개까지 열 수 있어요"
    editButton.state = isEditing ? .on : .off
    editButton.title = isEditing ? "편집 완료" : "레이아웃 편집"
  }

  private func matchesPreset(_ preset: LayoutPreset) -> Bool {
    if isTabbed { return preset == .single }
    if preset == .grid {
      func rows(_ node: LayoutNode) -> [Int]? {
        switch node {
        case .pane: return [1]
        case .split(_, .horizontal, _, .pane, .pane): return [2]
        case .split(_, .vertical, _, let first, let second):
          guard let a = rows(first), let b = rows(second) else { return nil }
          return a + b
        default: return nil
        }
      }
      guard let counts = rows(layout) else { return false }
      return counts.count >= 2 && counts.contains(2)
    }
    func shape(_ node: LayoutNode) -> String {
      switch node {
      case .pane: return "p"
      case .split(_, let axis, _, let a, let b): return "\(axis.rawValue)(\(shape(a)),\(shape(b)))"
      }
    }
    let count = layout.paneIDs.count
    guard
      preset == .single
        ? count == preset.defaultPaneCount : count >= preset.defaultPaneCount
    else { return false }
    return shape(layout) == shape(.preset(preset, ids: layout.paneIDs))
  }
}
