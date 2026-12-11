import AppKit
import ChopCore
import Testing

@testable import Chop

@MainActor
@Test func codexResumeReusesAnUntouchedShellAndReturnsToIt() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let previous = try #require(source.terminal)
  try await codexWait { previous.childPID > 0 && !previous.needsConfirmClose }
  try fixture.workspace.resumeCodex(.latest, from: source.id)
  let resumed = try #require(source.terminal)
  #expect(resumed !== previous)
  #expect(previous.surface == nil)
  #expect(fixture.workspace.focusedID == source.id)
  #expect(fixture.workspace.panes.count == 4)
  try await codexWait { fixture.log.contains("ARG=--last") }
  #expect(fixture.log.contains("CWD=\(fixture.one.path)\n"))
  try fixture.enter(resumed)
  try await codexWait {
    (resumed.outputSnapshot() ?? "").contains("CODEX_ENDED") && !resumed.needsConfirmClose
  }
  resumed.insertText(
    "printf 'AFTER_RESUME\\n'", replacementRange: NSRange(location: NSNotFound, length: 0))
  try fixture.enter(resumed)
  try await codexWait {
    (resumed.outputSnapshot() ?? "").components(separatedBy: "AFTER_RESUME").count >= 3
  }
}

// Each input path must preserve the existing surface, including unsubmitted IME/mobile input.
@MainActor
@Test(arguments: ["typed", "ime", "mobile"])
func codexResumePreservesUnsubmittedInputAndUsesTheRequestedFolder(_ input: String) async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let original = try #require(source.terminal)
  try await codexWait { original.childPID > 0 && !original.needsConfirmClose }
  if input == "ime" {
    original.setMarkedText(
      "작성 중", selectedRange: NSRange(location: 3, length: 0),
      replacementRange: NSRange(location: NSNotFound, length: 0))
  } else if input == "mobile" {
    try original.receiveMobileInput(
      MobileInput(
        requestID: UUID(), serverID: UUID(), terminalID: original.activityID, text: "KEEP_INPUT"))
  } else {
    original.insertText("KEEP_INPUT", replacementRange: NSRange(location: NSNotFound, length: 0))
  }
  let empty = try #require(fixture.workspace.panes[fixture.workspace.layout.paneIDs[1]])
  empty.workingDirectory = fixture.two.path
  try fixture.workspace.resumeCodex(.choose, from: source.id)
  #expect(source.terminal === original)
  #expect(fixture.workspace.focusedPane === empty)
  #expect(empty.workingDirectory == fixture.one.path)
  if input == "ime" { #expect(original.hasMarkedText()) }
  try await codexWait { fixture.log.contains("ARG=resume") }
  #expect(!fixture.log.contains("ARG=--last"))
  #expect(fixture.log.contains("CWD=\(fixture.one.path)\n"))
}

@MainActor
@Test func codexResumePreservesARunningJobAndEnforcesThePaneLimit() async throws {
  let fixture = try CodexPaneFixture(command: "/bin/cat")
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let original = try #require(source.terminal)
  try await codexWait { original.childPID > 0 && original.needsConfirmClose }
  try fixture.workspace.resumeCodex(.latest, from: source.id)
  #expect(source.terminal === original)
  #expect(fixture.workspace.focusedID != source.id)
  try await codexWait { fixture.log.contains("ARG=--last") }
  while fixture.workspace.canAddTerminal { fixture.workspace.addTerminal() }
  let identities = fixture.workspace.panes.mapValues { $0.terminal }
  #expect(fixture.workspace.panes.count == 16)
  #expect(throws: CodexResume.Failure.noSpace) {
    try fixture.workspace.resumeCodex(.latest, from: source.id)
  }
  #expect(fixture.workspace.panes.count == 16)
  for (id, terminal) in identities { #expect(fixture.workspace.panes[id]?.terminal === terminal) }
}

@MainActor
@Test func codexResumeRestoresFolderSelectionInTabbedWorkspaces() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let first = try #require(fixture.workspace.focusedPane.terminal)
  try await codexWait { first.childPID > 0 && !first.needsConfirmClose }
  try fixture.workspace.resumeCodex(.latest)
  try await codexWait { fixture.log.contains("CWD=\(fixture.one.path)\n") }
  fixture.workspace.focusedPane.closeTerminal()
  fixture.workspace.focusedPane.workingDirectory = fixture.two.path
  fixture.workspace.focusedPane.openTerminal()
  #expect(fixture.workspace.applyPreset(.single))
  let store = SessionStore(fileURL: fixture.root.appendingPathComponent("session.json"))
  try store.save(fixture.workspace.snapshot())
  let snapshot = try #require(store.load().snapshot)
  fixture.workspace.closeAll()
  fixture.install(snapshot: snapshot)
  fixture.workspace.startRestoredTerminals()
  let restored = try #require(fixture.workspace.focusedPane.terminal)
  try await codexWait { restored.childPID > 0 && !restored.needsConfirmClose }
  #expect(fixture.workspace.isTabbed)
  try fixture.workspace.resumeCodex(.latest)
  try await codexWait { fixture.log.contains("CWD=\(fixture.two.path)\n") }
  #expect(fixture.workspace.focusedPane.workingDirectory == fixture.two.path)
  #expect(fixture.workspace.isTabbed)
}

@MainActor
@Test func codexResumeRejectsMissingFoldersAndWebPanesWithoutChangingTheLayout() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  let source = fixture.workspace.focusedPane
  source.openTerminal()
  let previous = try #require(source.terminal)
  try await codexWait { previous.childPID > 0 && !previous.needsConfirmClose }
  let original = fixture.workspace.snapshot()
  try FileManager.default.removeItem(at: fixture.one)
  #expect(throws: CodexResume.Failure.invalidDirectory) {
    try fixture.workspace.resumeCodex(.latest)
  }
  #expect(fixture.workspace.layout == original.layout)
  #expect(source.terminal === previous)
  #expect(previous.surface != nil)
  source.closeTerminal()
  source.workingDirectory = fixture.one.path
  source.openWebPage(nil)
  let browser = try #require(source.browser)
  #expect(throws: CodexResume.Failure.webPane) {
    try fixture.workspace.resumeCodex(.latest)
  }
  #expect(source.browser === browser)
  #expect(fixture.workspace.layout == original.layout)
}

@MainActor
private final class CodexPaneFixture {
  let root: URL
  let one: URL
  let two: URL
  let engine: TerminalEngine
  let window: NSWindow
  var workspace: WorkspaceView!
  var log: String {
    (try? String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)) ?? ""
  }

  init(command: String? = nil) throws {
    _ = NSApplication.shared
    root = FileManager.default.temporaryDirectory.appendingPathComponent(
      "chop-codex-panes-\(UUID())")
    one = root.appendingPathComponent("project-one")
    two = root.appendingPathComponent("project-two")
    for directory in [one, two] {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let codex = root.appendingPathComponent("codex")
    try """
    #!/bin/sh
    printf 'CWD=%s\\n' "$PWD" >> '\(root.path)/launches'
    printf 'ARG=%s\\n' "$@" >> '\(root.path)/launches'
    printf 'CODEX_READY\\n'
    read -r line
    printf 'CODEX_ENDED\\n'
    """.write(to: codex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: codex.path)
    try """
    export PATH='\(root.path)':/usr/bin:/bin
    PROMPT='CHOP_READY> '
    precmd() { printf '\\e]133;A\\a'; }
    preexec() { printf '\\e]133;C\\a'; }

    """.write(
      to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    engine = TerminalEngine(
      clipboard: { nil },
      command: command ?? "/usr/bin/env 'ZDOTDIR=\(root.path)' /bin/zsh -i")
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("build/release/Chop.app/Contents/Resources")
    try engine.start(resources: resources)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    install()
    window.orderFront(nil)
  }

  func install(snapshot: WorkspaceSnapshot? = nil) {
    let directory = root.path
    workspace = WorkspaceView(
      engine: engine, snapshot: snapshot, initialDirectory: one.path,
      codexCommand: { path, mode in
        let command = try CodexResume.command(directory: path, mode: mode, shell: "/bin/zsh")
        return "/usr/bin/env 'ZDOTDIR=\(directory)' " + command
      })
    window.contentView = workspace
    workspace.layoutSubtreeIfNeeded()
  }

  func enter(_ terminal: TerminalView) throws {
    let event = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "\r",
        charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    terminal.keyDown(with: event)
  }

  func close() {
    workspace.closeAll()
    window.orderOut(nil)
    engine.shutdown()
    try? FileManager.default.removeItem(at: root)
  }
}

@MainActor
private func codexWait(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool)
  async throws
{
  for _ in 0..<300 {
    if condition() { return }
    try await Task.sleep(for: .milliseconds(20))
  }
  #expect(condition(), sourceLocation: sourceLocation)
  throw TerminalError.surface
}
