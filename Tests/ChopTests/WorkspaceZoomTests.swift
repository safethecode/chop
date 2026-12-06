import AppKit
import ChopCore
import GhosttyKit
import Testing

@testable import Chop

@MainActor
@Test func workspaceZoomRestoresBoundsAndMatchesOnlyZoomShortcuts() throws {
  let suite = "chop-zoom-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  #expect(WorkspaceZoom.load(from: defaults).percent == 100)
  WorkspaceZoom(percent: 80).save(to: defaults)
  #expect(WorkspaceZoom.load(from: defaults).percent == 80)
  for value in [Double.nan, .infinity, -50, 55, 1000] {
    defaults.set(value, forKey: "workspaceZoomPercent")
    #expect(WorkspaceZoom.load(from: defaults).percent == 100)
  }
  var zoom = WorkspaceZoom()
  for _ in 0..<30 { zoom = zoom.changing(.decrease) }
  #expect(zoom.percent == 60 && !zoom.canDecrease)
  for _ in 0..<30 { zoom = zoom.changing(.increase) }
  #expect(zoom.percent == 150 && !zoom.canIncrease)
  #expect(zoom.changing(.reset).percent == 100)
  func action(_ key: String, _ flags: NSEvent.ModifierFlags) throws -> WorkspaceZoom.Action? {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false,
        keyCode: 0))
    return WorkspaceZoom.action(for: event)
  }
  for modifier in [NSEvent.ModifierFlags.command, .control] {
    #expect(try action("+", modifier.union(.shift)) == .increase)
    #expect(try action("=", modifier) == .increase)
    #expect(try action("-", modifier) == .decrease)
    #expect(try action("0", modifier) == .reset)
  }
  #expect(try action("-", []) == nil)
  #expect(try action("-", [.command, .option]) == nil)
  #expect(try action("-", [.command, .control]) == nil)
  #expect(try action("c", .control) == nil)
}

@MainActor
@Test func workspaceZoomResizesNativeControlsWithoutAccumulatingTransforms() throws {
  _ = NSApplication.shared
  let workspace = WorkspaceView(engine: TerminalEngine())
  let host = WorkspaceZoomView(workspace: workspace, zoom: WorkspaceZoom())
  for _ in 0..<3 {
    for percent in [60, 100, 150, 80, 100] {
      host.applyZoom(WorkspaceZoom(percent: percent))
      for size in [NSSize(width: 1100, height: 720), NSSize(width: 900, height: 600)] {
        host.setFrameSize(size)
        let scale = CGFloat(percent) / 100
        #expect(abs(workspace.bounds.width - size.width / scale) < 0.01)
        #expect(abs(workspace.bounds.height - size.height / scale) < 0.01)
        let physical = host.convert(workspace.bounds, from: workspace)
        let outer = host.convert(physical, to: nil)
        #expect(abs(outer.width - size.width) < 0.01)
        #expect(abs(outer.height - size.height) < 0.01)
      }
    }
  }
  #expect(workspace.panes.count == 4)
  let suite = "chop-zoom-window-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defaults.set(FileManager.default.temporaryDirectory.path, forKey: "fileTreeRootPath")
  defer { defaults.removePersistentDomain(forName: suite) }
  let controller = WorkspaceWindowController(engine: TerminalEngine(), defaults: defaults)
  let window = try #require(controller.window)
  defer { window.orderOut(nil) }
  let original = window.frame
  controller.applyZoom(WorkspaceZoom(percent: 120))
  #expect(window.frame == original)
  #expect(window.contentLayoutRect.size == controller.zoomView.frame.size)
  #expect(controller.zoomView.bounds.height * 1.2 == controller.zoomView.frame.height)
  controller.applyZoom(WorkspaceZoom(percent: 150))
  if let screen = window.screen {
    #expect(window.contentMinSize.width <= screen.visibleFrame.width)
    #expect(window.contentMinSize.height <= screen.visibleFrame.height)
    if original.width <= screen.visibleFrame.width && original.height <= screen.visibleFrame.height
    {
      #expect(screen.visibleFrame.contains(window.frame))
    }
  }
}

@MainActor
@Test func workspaceZoomPreservesLiveTerminalsFocusAndAllProjectWindows() async throws {
  _ = NSApplication.shared
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory) }
  let script = directory.appendingPathComponent("zoom.py")
  try #"""
  import os,tty
  from pathlib import Path
  tty.setraw(0)
  os.write(1,'ZOOM_READY\r\n한글과 영문 terminal text\r\n'.encode())
  while True:
    data=os.read(0,4096)
    with open(Path.cwd()/'input.bin','ab') as output: output.write(data)
  """#.write(to: script, atomically: true, encoding: .utf8)
  let engine = TerminalEngine(command: "/usr/bin/python3 -u '\(script.path)'")
  try engine.start(
    resources: root.appendingPathComponent("build/release/Chop.app/Contents/Resources"))
  let suite = "chop-zoom-live-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defaults.set(directory.path, forKey: "fileTreeRootPath")
  let manager = WorkspaceWindowManager(
    engine: engine, zoomDefaults: defaults, clearDefaultsForWindow: { _ in },
    defaultsForWindow: { _ in defaults })
  defer {
    manager.shutdown()
    engine.shutdown()
    defaults.removePersistentDomain(forName: suite)
  }
  let one = manager.open(directory: directory.path)
  let two = manager.open(directory: directory.path)
  let terminal = try #require(one.pane.terminal)
  let other = try #require(two.pane.terminal)
  let window = try #require(one.window as? WorkspaceWindow)
  let deadline = ContinuousClock.now.advanced(by: .seconds(8))
  while terminal.outputSnapshot()?.contains("ZOOM_READY") != true, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  try #require(terminal.outputSnapshot()?.contains("ZOOM_READY") == true)
  let surface = try #require(terminal.surface)
  let otherSurface = other.surface
  let pids = [terminal.childPID, other.childPID]
  let size = ghostty_surface_size(surface)
  let frame = window.frame
  manager.activate(one.id)
  window.makeFirstResponder(terminal)
  terminal.setMarkedText(
    "조합 중", selectedRange: NSRange(location: 0, length: 0),
    replacementRange: NSRange(location: NSNotFound, length: 0))
  let key = try #require(
    NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: "-",
      charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27))
  #expect(window.performKeyEquivalent(with: key))
  manager.changeZoom(.decrease)
  #expect(manager.zoom.percent == 80)
  #expect(one.zoomView.zoom.percent == 80 && two.zoomView.zoom.percent == 80)
  #expect(window.frame == frame)
  #expect(terminal.surface == surface && other.surface == otherSurface)
  #expect([terminal.childPID, other.childPID] == pids)
  #expect(window.firstResponder === terminal && terminal.hasMarkedText())
  #expect(ghostty_surface_size(surface).columns > size.columns)
  #expect(ghostty_surface_size(surface).cell_width_px == size.cell_width_px)
  #expect(
    abs(terminal.convert(NSRect(x: 0, y: 0, width: 100, height: 100), to: nil).width - 80) < 0.1)
  #expect(
    !FileManager.default.fileExists(atPath: directory.appendingPathComponent("input.bin").path))
  for type in [NSEvent.EventType.keyDown, .keyUp] {
    window.sendEvent(
      try #require(
        NSEvent.keyEvent(
          with: type, location: .zero, modifierFlags: type == .keyDown ? .control : [],
          timestamp: 0,
          windowNumber: window.windowNumber, context: nil, characters: "-",
          charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27)))
  }
  #expect(manager.zoom.percent == 70)
  #expect(terminal.hasMarkedText())
  #expect(
    !FileManager.default.fileExists(atPath: directory.appendingPathComponent("input.bin").path))
  manager.changeZoom(.increase)
  let three = manager.open(directory: directory.path)
  #expect(three.zoomView.zoom.percent == 80)
  #expect(WorkspaceZoom.load(from: defaults).percent == 80)
  manager.changeZoom(.reset)
  #expect(manager.windows.values.allSatisfy { $0.zoomView.zoom.percent == 100 })
  #expect(terminal.surface == surface && terminal.childPID == pids[0])
  terminal.unmarkText()
}

@MainActor
@Test func workspaceZoomRefreshesScreenMinimumAndKeepsTheFileTreeReadable() throws {
  _ = NSApplication.shared
  let suite = "chop-zoom-screen-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defaults.set(FileManager.default.temporaryDirectory.path, forKey: "fileTreeRootPath")
  defer { defaults.removePersistentDomain(forName: suite) }
  var screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
  let controller = WorkspaceWindowController(
    engine: TerminalEngine(), defaults: defaults, visibleFrame: { _ in screen })
  let window = try #require(controller.window)
  defer { window.orderOut(nil) }
  controller.applyZoom(WorkspaceZoom(percent: 150))
  #expect(window.contentMinSize.width == 1335)
  for width: CGFloat in [1280, 1024] {
    screen.size.width = width
    controller.windowDidChangeScreen(
      Notification(name: NSWindow.didChangeScreenNotification, object: window))
    #expect(window.contentMinSize.width == width)
    window.setContentSize(NSSize(width: width, height: 720))
    controller.zoomView.layoutSubtreeIfNeeded()
    #expect(controller.content.isFileTreeVisible)
    #expect(controller.content.fileBrowser.frame.width >= WorkspaceSplitView.fileTreeMinimumWidth)
    let split = controller.content
    let minimum = split.splitView(split, constrainMinCoordinate: 0, ofSubviewAt: 0)
    let maximum = split.splitView(split, constrainMaxCoordinate: split.bounds.width, ofSubviewAt: 0)
    #expect(minimum <= maximum)
    #expect(split.fileBrowser.frame.minX - split.dividerThickness >= minimum)
  }
  #expect(controller.zoomView.zoom.percent == 150)
}

@MainActor
@Test func workspaceZoomKeepsNativeEditorsAndWebPageState() async throws {
  _ = NSApplication.shared
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let suite = "chop-zoom-web-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defaults.set(FileManager.default.temporaryDirectory.path, forKey: "fileTreeRootPath")
  defer { defaults.removePersistentDomain(forName: suite) }
  let server = try MobileAccessServer(
    resources: root.appendingPathComponent("Resources/MobileWeb"), defaults: defaults,
    catalog: { [] }, screen: { _ in nil }, input: { _ in })
  defer { server.stop() }
  try server.start(address: MobileNetworkAddress(address: "127.0.0.1", mask: "255.0.0.0"), port: 0)
  let controller = WorkspaceWindowController(engine: TerminalEngine(), defaults: defaults)
  let window = try #require(controller.window as? WorkspaceWindow)
  defer { window.orderOut(nil) }
  window.onZoomRequested = { action in
    controller.applyZoom(controller.zoomView.zoom.changing(action))
  }
  window.makeKeyAndOrderFront(nil)
  let deadline = ContinuousClock.now.advanced(by: .seconds(10))
  while server.pairingURL == nil, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  guard case .ready(let base) = server.state else {
    Issue.record("HTTP fixture did not start")
    return
  }
  controller.workspace.openWebPreview(base)
  let browser = try #require(controller.workspace.focusedPane.browser)
  defer { browser.close() }
  func script(_ code: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      browser.webView.evaluateJavaScript(code) { value, error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: String(describing: value ?? ""))
        }
      }
    }
  }
  while ContinuousClock.now < deadline,
    (try? await script("document.getElementById('device-name')?.value")) != "휴대폰"
  {
    try await Task.sleep(for: .milliseconds(20))
  }
  #expect(try await script("document.getElementById('device-name')?.value") == "휴대폰")
  _ = try await script("document.getElementById('device-name').value='한글 웹 입력'; 'ready'")
  browser.changeZoom(by: 0.25)
  window.makeFirstResponder(browser.webView)
  func decrease() throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "-",
        charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27))
    #expect(window.performKeyEquivalent(with: event))
  }
  try decrease()
  #expect(controller.zoomView.zoom.percent == 90)
  #expect(browser.webView.pageZoom == 1.25)
  #expect(try await script("document.getElementById('device-name').value") == "한글 웹 입력")
  func descendants(_ view: NSView) -> [NSView] {
    view.subviews.flatMap { [$0] + descendants($0) }
  }
  let search = try #require(
    descendants(controller.content.fileBrowser).compactMap { $0 as? NSSearchField }.first)
  window.makeFirstResponder(search)
  let editor = try #require(search.currentEditor() as? NSTextView)
  editor.string = "한글 입력 유지"
  editor.setSelectedRange(NSRange(location: 3, length: 2))
  try decrease()
  #expect(controller.zoomView.zoom.percent == 80)
  #expect(window.firstResponder === editor)
  #expect(editor.string == "한글 입력 유지" && editor.selectedRange() == NSRange(location: 3, length: 2))
  controller.applyZoom(WorkspaceZoom())
  #expect(browser.webView.pageZoom == 1.25)
  #expect(try await script("document.getElementById('device-name').value") == "한글 웹 입력")
}
