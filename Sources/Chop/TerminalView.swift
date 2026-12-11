// Input integration follows Ghostty's MIT-licensed AppKit embedder.
// See Resources/Ghostty-LICENSE and Dependencies/README.md.
import AppKit
import ChopCore
import GhosttyKit

@MainActor
final class TerminalView: NSView, @preconcurrency NSTextInputClient {
  private(set) var surface: ghostty_surface_t?
  private(set) var hasUserInput = false
  var onExit: (() -> Void)?
  var onFocus: (() -> Void)?
  var onMetadataChange: (() -> Void)?
  var onLocalServersChange: (() -> Void)?
  var onActivityChange: (() -> Void)?
  var onAttention: ((ProgramStatus) -> Void)?
  var onActivityAcknowledged: (() -> Void)?
  let activityID = UUID()
  private var activity = ProgramStatusRecords()
  private var hasProgramStatus = false
  var programStatus: ProgramStatus? { activity.display }
  private(set) var localServerURLs: [URL] = []
  private var serverSchemes: [LocalServer: Bool] = [:]
  private var serverDirectory: String?
  var childPID: Int32 { surface.map { chop_ghostty_surface_child_pid($0) } ?? 0 }
  var terminalTitle = "" { didSet { onMetadataChange?() } }
  var workingDirectory: String { didSet { onMetadataChange?() } }
  private var markedText = ""
  private var textAccumulator: [String]?
  private var mobilePaste: String?
  private var copyShortcutKeys: Set<UInt16> = []
  private var lastPixelSize: CGSize = .zero
  private var lastScale: CGFloat = 0
  private(set) var hoveredLink: String?
  var revealFile: (URL) -> Void = { url in
    var isDirectory: ObjCBool = false
    guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
      return
    }
    let isPackage = (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    if isDirectory.boolValue && !isPackage {
      NSWorkspace.shared.open(url)
    } else {
      NSWorkspace.shared.activateFileViewerSelecting([url])
    }
  }
  var openExternalURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

  override var acceptsFirstResponder: Bool { true }

  init(
    engine: TerminalEngine, workingDirectory: String,
    frame: NSRect = NSRect(x: 0, y: 0, width: 800, height: 600)
  ) throws {
    self.workingDirectory = workingDirectory
    super.init(
      frame: NSRect(
        origin: .zero, size: NSSize(width: max(1, frame.width), height: max(1, frame.height))))
    // Ghostty installs its IOSurface layer before enabling wantsLayer.
    // Enabling layer backing here would prevent that layer-hosting setup.
    setAccessibilityElement(true)
    setAccessibilityRole(.textArea)
    setAccessibilityLabel("터미널")
    guard let app = engine.app else { throw TerminalError.initialization }
    var config = ghostty_surface_config_new()
    config.platform_tag = GHOSTTY_PLATFORM_MACOS
    config.platform.macos.nsview = Unmanaged.passUnretained(self).toOpaque()
    config.userdata = Unmanaged.passUnretained(self).toOpaque()
    config.scale_factor = Double(NSScreen.main?.backingScaleFactor ?? 2)
    surface = workingDirectory.withCString {
      config.working_directory = $0
      if let command = engine.command {
        return command.withCString {
          config.command = $0
          return ghostty_surface_new(app, &config)
        }
      }
      return ghostty_surface_new(app, &config)
    }
    guard surface != nil else { throw TerminalError.surface }
    engine.register(self)
    registerForDraggedTypes([.fileURL])
    updateTrackingAreas()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Use init(engine:workingDirectory:).") }

  func runCodexAtUntouchedPrompt(_ command: String) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while clock.now < deadline {
      try Task.checkCancellation()
      guard surface != nil else { throw CancellationError() }
      guard !hasUserInput, !hasMarkedText() else { throw CodexResume.Failure.inputChanged }
      if isIdleForCodex {
        insertText(command, replacementRange: NSRange(location: NSNotFound, length: 0))
        sendMobileKey(.enter)
        return
      }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw CodexResume.Failure.shellNotReady
  }

  var isIdleForCodex: Bool {
    childPID > 0 && (!needsConfirmClose || TerminalPrompt.isReady(pid: childPID))
  }

  func applyAppearance(_ mode: AppearanceMode) {
    appearance = mode.appearance
    guard let surface else { return }
    ghostty_surface_set_color_scheme(surface, mode.ghosttyScheme)
    ghostty_surface_refresh(surface)
  }

  func close() {
    mobilePaste = nil
    copyShortcutKeys.removeAll()
    setHoveredLink(nil)
    activity = ProgramStatusRecords()
    onActivityAcknowledged?()
    updateLocalServers([])
    if let surface { ghostty_surface_free(surface) }
    surface = nil
  }

  func updateLocalServers(_ listeners: [LocalServer]) {
    serverDirectory = workingDirectory
    let text = listeners.isEmpty ? "" : serverScreenText()
    var schemes: [LocalServer: Bool] = [:]
    let urls = listeners.map {
      let url = $0.browserURL(screenText: text, preferringHTTPS: serverSchemes[$0] ?? false)
      schemes[$0] = url.scheme == "https"
      return url
    }
    serverSchemes = schemes
    guard urls != localServerURLs else { return }
    localServerURLs = urls
    onLocalServersChange?()
  }

  func serverDiscoveryTarget() -> LocalServerDiscovery.Target {
    let remembered =
      !localServerURLs.isEmpty && serverDirectoryMatches
      ? Set(localServerURLs.compactMap { $0.port.flatMap(UInt16.init(exactly:)) }) : []
    return .init(
      rootPID: childPID, workingDirectory: workingDirectory,
      advertisedPorts: LocalServer.advertisedPorts(in: serverScreenText()).union(remembered))
  }

  private var serverDirectoryMatches: Bool {
    guard let serverDirectory else { return false }
    // Ordinary polling needs no filesystem reads; resolve aliases only after a directory change.
    if serverDirectory == workingDirectory { return true }
    let previous = URL(fileURLWithPath: serverDirectory, isDirectory: true)
      .resolvingSymlinksInPath().standardizedFileURL.path
    let current = URL(fileURLWithPath: workingDirectory, isDirectory: true)
      .resolvingSymlinksInPath().standardizedFileURL.path
    return previous == current
  }

  private func serverScreenText() -> String {
    guard let surface else { return "" }
    // ACTIVE covers the current output screen, never the unbounded scrollback or user selection.
    let selection = ghostty_selection_s(
      top_left: ghostty_point_s(
        tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
      bottom_right: ghostty_point_s(
        tag: GHOSTTY_POINT_ACTIVE, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
      rectangle: false)
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text), let contents = text.text else {
      return ""
    }
    defer { ghostty_surface_free_text(surface, &text) }
    return Self.screenSuffix(contents, count: Int(text.text_len))
  }

  static func screenSuffix(_ contents: UnsafePointer<CChar>, count: Int, limit: Int = 32_768)
    -> String
  {
    var start = max(0, count - max(0, limit))
    while start < count, UInt8(bitPattern: contents[start]) & 0xC0 == 0x80 { start += 1 }
    let bytes = UnsafeBufferPointer(start: contents.advanced(by: start), count: count - start)
    return String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  func mobileOutput() -> String? {
    guard surface != nil else { return nil }
    let text = serverScreenText()
    guard
      let end = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards)?
        .upperBound
    else { return "" }
    return String(text[..<end])
  }

  func takeMobilePaste() -> String? {
    defer { mobilePaste = nil }
    return mobilePaste
  }

  func receiveMobileInput(_ input: MobileInput) throws {
    guard surface != nil, childPID > 0 else { throw MobileInputFailure.closed }
    guard !hasMarkedText(), textAccumulator == nil else { throw MobileInputFailure.busy }
    hasUserInput = true
    if let text = input.text {
      // Reuse Ghostty's bracketed-paste handling without changing the system clipboard.
      mobilePaste = text
      defer { mobilePaste = nil }
      performBinding("paste_from_clipboard")
      guard mobilePaste == nil else { throw MobileInputFailure.busy }
    }
    if let key = input.key { sendMobileKey(key) }
    if input.submit { sendMobileKey(.enter) }
  }

  private func sendMobileKey(_ value: MobileKey) {
    guard let surface else { return }
    var key = ghostty_input_key_s()
    key.keycode =
      switch value {
      case .enter: 36
      case .tab: 48
      case .escape: 53
      case .up: 126
      case .down: 125
      case .interrupt: 8
      }
    if value == .interrupt {
      key.mods = GHOSTTY_MODS_CTRL
      key.unshifted_codepoint = 99
    }
    key.action = GHOSTTY_ACTION_PRESS
    _ = ghostty_surface_key(surface, key)
    key.action = GHOSTTY_ACTION_RELEASE
    _ = ghostty_surface_key(surface, key)
  }

  var needsConfirmClose: Bool {
    surface.map { ghostty_surface_needs_confirm_quit($0) } ?? false
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    setVisible(window != nil)
    updateSize()
  }

  func setVisible(_ visible: Bool) {
    guard let surface else { return }
    ghostty_surface_set_occlusion(surface, visible)
    if visible { ghostty_surface_refresh(surface) }
  }

  override func layout() {
    super.layout()
    updateSize()
  }

  override func viewDidChangeBackingProperties() {
    super.viewDidChangeBackingProperties()
    updateSize()
  }

  private func updateSize() {
    guard let surface, bounds.width > 0, bounds.height > 0 else { return }
    let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    let pixels = CGSize(width: bounds.width * scale, height: bounds.height * scale)
    guard pixels != lastPixelSize || scale != lastScale else { return }
    lastPixelSize = pixels
    lastScale = scale
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    layer?.contentsScale = scale
    CATransaction.commit()
    ghostty_surface_set_content_scale(surface, scale, scale)
    ghostty_surface_set_size(surface, UInt32(bounds.width * scale), UInt32(bounds.height * scale))
    ghostty_surface_refresh(surface)
  }

  override func becomeFirstResponder() -> Bool {
    acknowledgeActivity()
    if let surface { ghostty_surface_set_focus(surface, true) }
    onFocus?()
    return true
  }

  override func resignFirstResponder() -> Bool {
    copyShortcutKeys.removeAll()
    if let surface { ghostty_surface_set_focus(surface, false) }
    return true
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    if copySelectionShortcut(event) { return true }
    return super.performKeyEquivalent(with: event)
  }

  private func copySelectionShortcut(_ event: NSEvent) -> Bool {
    guard event.type == .keyDown, surface != nil, window?.firstResponder === self,
      event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command
    else { return false }
    let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
    // Korean and other non-Latin input methods may report a composed character for the C key.
    // Latin layouts use their actual character so Dvorak shortcuts retain their normal position.
    let nonLatinC = event.keyCode == 8 && (key.isEmpty || !key.unicodeScalars.allSatisfy(\.isASCII))
    guard key == "c" || nonLatinC else { return false }
    copyShortcutKeys.insert(event.keyCode)
    copy(nil)
    return true
  }

  override func keyDown(with event: NSEvent) {
    if copySelectionShortcut(event) { return }
    hasUserInput = true
    acknowledgeActivity()
    let wasComposing = hasMarkedText()
    textAccumulator = []
    interpretKeyEvents([event])
    let text = textAccumulator ?? []
    textAccumulator = nil
    syncPreedit()
    if text.isEmpty {
      sendKey(
        event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS,
        text: event.characters, composing: wasComposing || hasMarkedText())
    } else {
      for item in text {
        sendKey(
          event, action: event.isARepeat ? GHOSTTY_ACTION_REPEAT : GHOSTTY_ACTION_PRESS,
          text: item, composing: false)
      }
    }
  }

  override func keyUp(with event: NSEvent) {
    if copyShortcutKeys.remove(event.keyCode) != nil { return }
    sendKey(event, action: GHOSTTY_ACTION_RELEASE, text: nil, composing: hasMarkedText())
  }

  private func sendKey(
    _ event: NSEvent, action: ghostty_input_action_e, text: String?, composing: Bool
  ) {
    guard let surface else { return }
    var key = ghostty_input_key_s()
    key.action = action
    key.keycode = UInt32(event.keyCode)
    key.mods = Self.modifiers(event.modifierFlags)
    key.consumed_mods = Self.modifiers(event.modifierFlags.subtracting([.command, .control]))
    key.unshifted_codepoint =
      event.characters(byApplyingModifiers: [])?.unicodeScalars.first?.value ?? 0
    key.composing = composing
    // Control and function keys must be encoded by Ghostty, never as text.
    if let text, let first = text.unicodeScalars.first,
      first.value >= 0x20, !(0xF700...0xF8FF).contains(first.value)
    {
      text.withCString {
        key.text = $0
        _ = ghostty_surface_key(surface, key)
      }
    } else {
      _ = ghostty_surface_key(surface, key)
    }
  }

  static func modifiers(_ flags: NSEvent.ModifierFlags) -> ghostty_input_mods_e {
    var value: UInt32 = 0
    if flags.contains(.shift) { value |= GHOSTTY_MODS_SHIFT.rawValue }
    if flags.contains(.control) { value |= GHOSTTY_MODS_CTRL.rawValue }
    if flags.contains(.option) { value |= GHOSTTY_MODS_ALT.rawValue }
    if flags.contains(.command) { value |= GHOSTTY_MODS_SUPER.rawValue }
    if flags.contains(.capsLock) { value |= GHOSTTY_MODS_CAPS.rawValue }
    return ghostty_input_mods_e(value)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero,
        options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
  }

  override func mouseMoved(with event: NSEvent) {
    guard let surface else { return }
    let point = convert(event.locationInWindow, from: nil)
    ghostty_surface_mouse_pos(
      surface, point.x, bounds.height - point.y, Self.modifiers(event.modifierFlags))
  }

  override func flagsChanged(with event: NSEvent) {
    guard let surface, let window else { return }
    let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
    ghostty_surface_mouse_pos(
      surface, point.x, bounds.height - point.y, Self.modifiers(event.modifierFlags))
  }

  func setMouseShape(_ shape: ghostty_action_mouse_shape_e) {
    if shape == GHOSTTY_MOUSE_SHAPE_POINTER {
      NSCursor.pointingHand.set()
    } else {
      NSCursor.iBeam.set()
    }
  }

  func setHoveredLink(_ text: String?) {
    hoveredLink = text
    toolTip = text.map { "⌘클릭하여 열기\n\($0)" }
  }

  func openLink(_ text: String, workingDirectory directory: String? = nil) {
    guard surface != nil else { return }
    if let url = TerminalFileLink.localURL(
      for: text,
      workingDirectory: URL(fileURLWithPath: directory ?? workingDirectory, isDirectory: true))
    {
      revealFile(url)
    } else if let url = URL(string: text), let scheme = url.scheme,
      scheme.lowercased() != "file"
    {
      openExternalURL(url)
    }
  }

  override func mouseDown(with event: NSEvent) {
    hasUserInput = true
    acknowledgeActivity()
    window?.makeFirstResponder(self)
    mouseMoved(with: event)
    if let surface {
      _ = ghostty_surface_mouse_button(
        surface, GHOSTTY_MOUSE_PRESS, GHOSTTY_MOUSE_LEFT, Self.modifiers(event.modifierFlags))
    }
  }

  override func mouseUp(with event: NSEvent) {
    mouseMoved(with: event)
    if let surface {
      _ = ghostty_surface_mouse_button(
        surface, GHOSTTY_MOUSE_RELEASE, GHOSTTY_MOUSE_LEFT, Self.modifiers(event.modifierFlags))
    }
  }

  override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }

  static func fileDropText(from pasteboard: NSPasteboard) -> String? {
    guard
      let urls = pasteboard.readObjects(
        forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    else { return nil }
    return TerminalFileDrop.text(for: urls)
  }

  override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
    return surface != nil && window != nil
      && Self.fileDropText(from: sender.draggingPasteboard) != nil
      ? .copy : []
  }

  override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
    draggingEntered(sender)
  }

  override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    draggingEntered(sender) == .copy
  }

  override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
    insertDroppedFiles(from: sender.draggingPasteboard)
  }

  /// Insert into the existing target surface after AppKit finishes its native drag tracking.
  @discardableResult
  func insertDroppedFiles(from pasteboard: NSPasteboard) -> Bool {
    guard surface != nil, window != nil, let text = Self.fileDropText(from: pasteboard) else {
      return false
    }
    DispatchQueue.main.async { [weak self] in
      guard let self, self.surface != nil, let window = self.window else { return }
      window.makeFirstResponder(self)
      self.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }
    return true
  }

  override func scrollWheel(with event: NSEvent) {
    guard let surface else { return }
    let momentum: Int32
    switch event.momentumPhase {
    case .began: momentum = 1
    case .stationary: momentum = 2
    case .changed: momentum = 3
    case .ended: momentum = 4
    case .cancelled: momentum = 5
    case .mayBegin: momentum = 6
    default: momentum = 0
    }
    let mods = (event.hasPreciseScrollingDeltas ? 1 : 0) | (momentum << 1)
    ghostty_surface_mouse_scroll(surface, event.scrollingDeltaX, event.scrollingDeltaY, mods)
  }

  @objc func copy(_ sender: Any?) { performBinding("copy_to_clipboard") }
  @objc func paste(_ sender: Any?) {
    hasUserInput = true
    performBinding("paste_from_clipboard")
  }
  override func selectAll(_ sender: Any?) { performBinding("select_all") }
  override func scrollPageUp(_ sender: Any?) { performBinding("scroll_page_up") }
  override func scrollPageDown(_ sender: Any?) { performBinding("scroll_page_down") }
  @objc func scrollToTop(_ sender: Any?) { performBinding("scroll_to_top") }
  @objc func scrollToBottom(_ sender: Any?) { performBinding("scroll_to_bottom") }

  private func performBinding(_ action: String) {
    if let surface {
      action.withCString {
        _ = ghostty_surface_binding_action(surface, $0, UInt(action.utf8.count))
      }
    }
  }

  func hasMarkedText() -> Bool { !markedText.isEmpty }
  func markedRange() -> NSRange {
    hasMarkedText()
      ? NSRange(location: 0, length: (markedText as NSString).length)
      : NSRange(location: NSNotFound, length: 0)
  }
  func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
  func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

  func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
    markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    if !markedText.isEmpty { hasUserInput = true }
    if textAccumulator == nil { syncPreedit() }
  }

  func unmarkText() {
    markedText = ""
    syncPreedit()
  }

  func insertText(_ string: Any, replacementRange: NSRange) {
    let value = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    if !value.isEmpty { hasUserInput = true }
    unmarkText()
    if textAccumulator != nil {
      textAccumulator?.append(value)
    } else if let surface {
      value.withCString { ghostty_surface_text(surface, $0, UInt(value.utf8.count)) }
    }
  }

  override func doCommand(by selector: Selector) {}

  private func syncPreedit() {
    guard let surface else { return }
    if markedText.isEmpty {
      ghostty_surface_preedit(surface, nil, 0)
    } else {
      markedText.withCString { ghostty_surface_preedit(surface, $0, UInt(markedText.utf8.count)) }
    }
  }

  func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?)
    -> NSAttributedString?
  { nil }
  func characterIndex(for point: NSPoint) -> Int { 0 }

  func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
    guard let surface, let window else { return .zero }
    var x = 0.0
    var y = 0.0
    var width = 0.0
    var height = 0.0
    ghostty_surface_ime_point(surface, &x, &y, &width, &height)
    let rect = NSRect(x: x, y: bounds.height - y, width: max(width, 1), height: max(height, 1))
    return window.convertToScreen(convert(rect, to: nil))
  }

  func outputSnapshot() -> String? {
    guard let surface else { return nil }
    let selection = ghostty_selection_s(
      top_left: ghostty_point_s(
        tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
      bottom_right: ghostty_point_s(
        tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
      rectangle: false)
    var text = ghostty_text_s()
    guard ghostty_surface_read_text(surface, selection, &text), let contents = text.text else {
      return nil
    }
    defer { ghostty_surface_free_text(surface, &text) }
    let bytes = UnsafeBufferPointer(start: contents, count: Int(text.text_len))
    return String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
  }

  override func accessibilityValue() -> Any? { outputSnapshot() ?? "" }

  func receiveProgramStatus(_ body: String) {
    guard let report = ProgramStatus.parse(body) else { return }
    hasProgramStatus = true
    applyActivity(report)
  }

  func beginActivityPrompt() {
    let previous = programStatus
    activity.beginPrompt()
    publishActivityChange(from: previous)
  }

  func resetActivity() {
    activity = ProgramStatusRecords()
    hasProgramStatus = false
    onActivityAcknowledged?()
    onActivityChange?()
  }

  func receiveProgress(state: ghostty_action_progress_report_state_e, progress: Int8) {
    guard !hasProgramStatus else { return }
    let next: String
    switch state {
    case GHOSTTY_PROGRESS_STATE_SET, GHOSTTY_PROGRESS_STATE_INDETERMINATE: next = "working"
    case GHOSTTY_PROGRESS_STATE_PAUSE: next = "idle"
    case GHOSTTY_PROGRESS_STATE_ERROR: next = "error"
    case GHOSTTY_PROGRESS_STATE_REMOVE:
      guard programStatus?.state == .working || programStatus?.state == .blocked else { return }
      next = "done"
    default: return
    }
    let percentage = (0...100).contains(progress) ? ":progress=\(progress)" : ""
    if let report = ProgramStatus.parse("state=\(next)\(percentage)") { applyActivity(report) }
  }

  private func applyActivity(_ report: ProgramStatus) {
    let previous = programStatus
    activity.apply(report, observed: isActivityObserved)
    publishActivityChange(from: previous)
  }

  private var isActivityObserved: Bool {
    NSApp.isActive && window?.isKeyWindow == true && window?.firstResponder === self
  }

  func refreshActivityFocus() {
    if isActivityObserved { acknowledgeActivity() }
  }

  private func publishActivityChange(from previous: ProgramStatus?) {
    let current = programStatus
    if previous != current { onActivityChange?() }
    if current == nil || current?.state == .working || current?.state == .idle {
      onActivityAcknowledged?()
    }
    if !isActivityObserved, let current,
      current.state == .blocked || current.state == .done || current.state == .error,
      previous?.id != current.id || previous?.state != current.state
        || previous?.kind != current.kind
    {
      onAttention?(current)
    }
  }

  private func acknowledgeActivity() {
    let previous = programStatus
    activity.acknowledge()
    if previous != programStatus { onActivityChange?() }
    onActivityAcknowledged?()
  }
}
