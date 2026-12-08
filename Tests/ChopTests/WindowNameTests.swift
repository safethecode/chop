import AppKit
import ChopCore
import Testing

@testable import Chop

@MainActor
@Test func windowNamesRestoreIndependentlyAndStayInApplicationSnapshots() async throws {
  _ = NSApplication.shared
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    .appendingPathComponent("프로젝트")
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: directory.deletingLastPathComponent()) }
  let suite = "chop-window-name-\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defaults.set(directory.path, forKey: "fileTreeRootPath")
  let engine = TerminalEngine(command: "/bin/sh")
  try engine.start(
    resources: root.appendingPathComponent("build/release/Chop.app/Contents/Resources"))
  let manager = WorkspaceWindowManager(
    engine: engine, zoomDefaults: defaults, clearDefaultsForWindow: { _ in },
    defaultsForWindow: { _ in defaults })
  var savedIDs: [UUID] = []
  let previousMenu = NSApp.windowsMenu
  let windowMenu = NSMenu(title: "윈도우")
  NSApp.windowsMenu = windowMenu
  defer {
    manager.shutdown()
    engine.shutdown()
    defaults.removePersistentDomain(forName: suite)
    for id in savedIDs { NSWindow.removeFrame(usingName: "ChopWorkspaceWindow-\(id.uuidString)") }
    NSApp.windowsMenu = previousMenu
  }
  let first = manager.open(directory: directory.path)
  let firstSnapshot = manager.snapshot().windows[0]
  let secondID = UUID()
  let second = manager.open(
    snapshot: WorkspaceWindowSnapshot(
      id: secondID, projectDirectory: directory.path, workspace: firstSnapshot.workspace,
      name: "내 서비스 · 서버"))
  savedIDs = [first.id, secondID]
  #expect(first.window?.title == "프로젝트 — Chop")
  #expect(second.window?.title == "내 서비스 · 서버 — Chop")
  #expect(second.projectDirectory == directory.path)
  #expect(manager.snapshot().windows.first { $0.id == secondID }?.name == "내 서비스 · 서버")
  let terminal = try #require(first.pane.terminal)
  let surface = terminal.surface
  let deadline = ContinuousClock.now.advanced(by: .seconds(8))
  while terminal.childPID <= 0, ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  let pid = terminal.childPID
  try #require(pid > 0)
  manager.activate(first.id)
  first.window?.makeFirstResponder(terminal)
  terminal.setMarkedText(
    "입력 중", selectedRange: NSRange(location: 0, length: 0),
    replacementRange: NSRange(location: NSNotFound, length: 0))
  let layout = first.workspace.layout
  let browserRoot = first.content.fileBrowser.rootURL
  var changes = 0
  manager.onChange = { changes += 1 }
  #expect(first.rename(to: "  내 서비스 · 화면  "))
  #expect(first.window?.title == "내 서비스 · 화면 — Chop")
  #expect(second.window?.title == "내 서비스 · 서버 — Chop")
  #expect(windowMenu.items.contains { $0.title == "내 서비스 · 화면 — Chop" })
  #expect(terminal.surface == surface && terminal.childPID == pid)
  #expect(first.window?.firstResponder === terminal && terminal.hasMarkedText())
  #expect(first.workspace.layout == layout && first.content.fileBrowser.rootURL == browserRoot)
  #expect(first.projectDirectory == directory.path && terminal.workingDirectory == directory.path)
  #expect(changes == 1)
  #expect(first.rename(to: "내 서비스 · 화면"))
  #expect(changes == 1)
  for invalid in [
    "두\n줄", "두\u{2028}줄", "두\u{2029}줄", "이름\n", "\n이름", "\n", "이름\u{1b}",
    "숨김\u{202e}이름", String(repeating: "가", count: 65),
  ] {
    #expect(!first.rename(to: invalid))
    #expect(first.window?.title == "내 서비스 · 화면 — Chop")
  }
  #expect(changes == 1)
  let store = SessionStore(
    fileURL: directory.deletingLastPathComponent().appendingPathComponent("session.json"))
  try store.save(manager.snapshot())
  let restored = try #require(store.loadApplication().snapshot)
  #expect(restored.windows.first { $0.id == first.id }?.name == "내 서비스 · 화면")
  #expect(restored.windows.first { $0.id == secondID }?.name == "내 서비스 · 서버")
  #expect(first.rename(to: "  "))
  #expect(first.name == nil && first.window?.title == "프로젝트 — Chop")
  #expect(windowMenu.items.contains { $0.title == "프로젝트 — Chop" })
  #expect(manager.snapshot().windows.first { $0.id == first.id }?.name == nil)
  #expect(changes == 2)
  #expect(first.rename(to: String(repeating: "가", count: 64)))
  #expect(first.name?.count == 64)
  terminal.unmarkText()
}
