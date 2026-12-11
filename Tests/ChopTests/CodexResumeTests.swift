import AppKit
import ChopCore
import Testing

@testable import Chop

@MainActor
@Test func codexResumeReusesBashWithoutAutomaticShellIntegration() async throws {
  let fixture = try CodexPaneFixture(shell: "/bin/bash")
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let terminal = try #require(source.terminal)
  try await codexWait { source.canResumeCodexInPlace }
  #expect(terminal.needsConfirmClose)
  try await fixture.workspace.resumeCodex(.latest)
  #expect(source.terminal === terminal)
  #expect(fixture.workspace.focusedID == source.id)
  try await codexWait { fixture.log.contains("ARG=--last") }
}

@MainActor
@Test func codexResumeClearsTheReusedEmptyPanesUnrelatedMissingDirectory() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let terminal = try #require(source.terminal)
  try await codexWait { terminal.childPID > 0 && !terminal.needsConfirmClose }
  terminal.insertText("KEEP_INPUT", replacementRange: NSRange(location: NSNotFound, length: 0))
  let empty = try #require(fixture.workspace.panes[fixture.workspace.layout.paneIDs[1]])
  empty.workingDirectory = source.workingDirectory
  empty.unresolvedDirectory = fixture.root.appendingPathComponent("deleted-other-project").path
  try await fixture.workspace.resumeCodex(.latest, from: source.id)
  #expect(fixture.workspace.focusedPane === empty)
  #expect(empty.unresolvedDirectory == nil)
  #expect(
    fixture.workspace.snapshot().panes.first { $0.id == empty.id }?.unresolvedDirectory == nil)
}

@MainActor
@Test func codexResumeCoalescesRepeatedRequestsWhileTheShellStarts() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let terminal = try #require(source.terminal)
  try await codexWait { terminal.childPID > 0 && !terminal.needsConfirmClose }
  terminal.insertText("KEEP_INPUT", replacementRange: NSRange(location: NSNotFound, length: 0))
  let hold = fixture.root.appendingPathComponent("hold")
  try Data().write(to: hold)
  let launch = Task { try await fixture.workspace.resumeCodex(.latest, from: source.id) }
  try await codexWait { !fixture.workspace.canResumeCodex }
  let pendingID = fixture.workspace.focusedID
  try await fixture.workspace.resumeCodex(.choose, from: source.id)
  #expect(fixture.workspace.focusedID == pendingID)
  #expect(fixture.workspace.panes.count == 4)
  try FileManager.default.removeItem(at: hold)
  try await launch.value
  try await codexWait { fixture.log.contains("ARG=resume") }
  #expect(fixture.log.components(separatedBy: "ARG=resume").count == 2)
  #expect(fixture.log.contains("ARG=--last"))
  #expect(source.terminal === terminal)
}

@MainActor
@Test func codexResumeDoesNotAppendACommandWhenInputArrivesDuringStartup() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  let hold = fixture.root.appendingPathComponent("hold")
  try Data().write(to: hold)
  fixture.workspace.startRestoredTerminals()
  let terminal = try #require(fixture.workspace.focusedPane.terminal)
  let launch = Task { try await terminal.runCodexAtUntouchedPrompt("SHOULD_NOT_RUN") }
  await Task.yield()
  terminal.insertText("KEEP_INPUT", replacementRange: NSRange(location: NSNotFound, length: 0))
  do {
    try await launch.value
    Issue.record("A launch must not append its command to incoming input")
  } catch { #expect(error as? CodexResume.Failure == .inputChanged) }
  #expect(terminal.surface != nil)
  #expect(fixture.log.isEmpty)
  try FileManager.default.removeItem(at: hold)
}

@MainActor
@Test func codexResumeKeepsBundledShellIntegrationAfterReturning() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let initial = try #require(fixture.workspace.focusedPane.terminal)
  try await codexWait { initial.childPID > 0 && !initial.needsConfirmClose }
  try await fixture.workspace.resumeCodex(.latest)
  try await codexWait { fixture.log.contains("ARG=--last") }
  let terminal = try #require(fixture.workspace.focusedPane.terminal)
  try fixture.enter(terminal)
  try await codexWait { (terminal.outputSnapshot() ?? "").contains("CODEX_ENDED") }
  terminal.insertText(
    "cd '\(fixture.two.path)'", replacementRange: NSRange(location: NSNotFound, length: 0))
  try fixture.enter(terminal)
  try await codexWait {
    terminal.workingDirectory == fixture.two.path && !terminal.needsConfirmClose
  }
  try await fixture.workspace.resumeCodex(.latest)
  try await codexWait { fixture.log.contains("CWD=\(fixture.two.path)\n") }
}

@MainActor
@Test func codexResumeDoesNotUseHomeAfterRestoringADeletedProjectTwice() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let saved = fixture.workspace.snapshot()
  fixture.workspace.closeAll()
  try FileManager.default.removeItem(at: fixture.one)
  fixture.install(snapshot: saved)
  fixture.workspace.onMissingDirectories = { _ in }
  fixture.workspace.startRestoredTerminals()
  let store = SessionStore(fileURL: fixture.root.appendingPathComponent("missing-session.json"))
  try store.save(fixture.workspace.snapshot())
  let fallback = try #require(store.load().snapshot)
  fixture.workspace.closeAll()
  fixture.install(snapshot: fallback)
  fixture.workspace.onMissingDirectories = { _ in }
  fixture.workspace.startRestoredTerminals()
  let terminal = try #require(fixture.workspace.focusedPane.terminal)
  try await codexWait { terminal.childPID > 0 && !terminal.needsConfirmClose }
  do {
    try await fixture.workspace.resumeCodex(.latest)
    Issue.record("A missing restored project must not resume a home-directory conversation")
  } catch { #expect(error as? CodexResume.Failure == .invalidDirectory) }
  #expect(fixture.log.isEmpty)
}

@MainActor
@Test func codexResumeReusesAnUntouchedShellAndReturnsToIt() async throws {
  let fixture = try CodexPaneFixture()
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let previous = try #require(source.terminal)
  try await codexWait { previous.childPID > 0 && !previous.needsConfirmClose }
  try await fixture.workspace.resumeCodex(.latest, from: source.id)
  let resumed = try #require(source.terminal)
  #expect(resumed === previous)
  #expect(previous.surface != nil)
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
  try await fixture.workspace.resumeCodex(.choose, from: source.id)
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
  let fixture = try CodexPaneFixture(initialJob: true)
  defer { fixture.close() }
  fixture.workspace.startRestoredTerminals()
  let source = fixture.workspace.focusedPane
  let original = try #require(source.terminal)
  try await codexWait { original.childPID > 0 && original.needsConfirmClose }
  try await fixture.workspace.resumeCodex(.latest, from: source.id)
  #expect(source.terminal === original)
  #expect(fixture.workspace.focusedID != source.id)
  try await codexWait { fixture.log.contains("ARG=--last") }
  while fixture.workspace.canAddTerminal { fixture.workspace.addTerminal() }
  let identities = fixture.workspace.panes.mapValues { $0.terminal }
  #expect(fixture.workspace.panes.count == 16)
  await #expect(throws: CodexResume.Failure.noSpace) {
    try await fixture.workspace.resumeCodex(.latest, from: source.id)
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
  try await fixture.workspace.resumeCodex(.latest)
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
  try await fixture.workspace.resumeCodex(.latest)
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
  await #expect(throws: CodexResume.Failure.invalidDirectory) {
    try await fixture.workspace.resumeCodex(.latest)
  }
  #expect(fixture.workspace.layout == original.layout)
  #expect(source.terminal === previous)
  #expect(previous.surface != nil)
  source.closeTerminal()
  source.workingDirectory = fixture.one.path
  source.openWebPage(nil)
  let browser = try #require(source.browser)
  await #expect(throws: CodexResume.Failure.webPane) {
    try await fixture.workspace.resumeCodex(.latest)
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

  init(initialJob: Bool = false, shell: String = "/bin/zsh -i") throws {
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
    let initial =
      initialJob
      ? "if [[ ! -f '\(root.path)/started' ]]; then : > '\(root.path)/started'; /bin/cat; fi\n" : ""
    try """
    export PATH='\(root.path)':/usr/bin:/bin
    PROMPT='CHOP_READY> '
    PS1='CHOP_READY> '
    while [[ -f '\(root.path)/hold' ]]; do /bin/sleep 0.02; done
    \(initial)

    """.write(
      to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
    try FileManager.default.copyItem(
      at: root.appendingPathComponent(".zshrc"), to: root.appendingPathComponent(".bashrc"))
    engine = TerminalEngine(
      clipboard: { nil },
      command: shell == "/bin/bash"
        ? "/bin/bash --noprofile --norc -i" : shell)
    let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("build/release/Chop.app/Contents/Resources")
    let isolatedResources = root.appendingPathComponent("resources")
    try FileManager.default.copyItem(at: resources, to: isolatedResources)
    let config = isolatedResources.appendingPathComponent("terminal.conf")
    let text = try String(contentsOf: config, encoding: .utf8)
    let integration =
      shell == "/bin/bash"
      ? "\nshell-integration = none\nenv = PATH=\(root.path):/usr/bin:/bin\n" : ""
    try (text + "\nenv = GHOSTTY_ZSH_ZDOTDIR=\(root.path)\n" + integration).write(
      to: config, atomically: true, encoding: .utf8)
    try engine.start(resources: isolatedResources)
    window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    install()
    window.orderFront(nil)
  }

  func install(snapshot: WorkspaceSnapshot? = nil) {
    workspace = WorkspaceView(
      engine: engine, snapshot: snapshot, initialDirectory: one.path,
      codexCommand: { path, mode in
        let launcher = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
          .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
            "Resources/codex-resume.sh")
        let command = try CodexResume.command(directory: path, mode: mode, launcher: launcher.path)
        return command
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
