import Foundation
import Testing

@testable import ChopCore

@Test func codexResumeUsesTheParentShellStartupPath() throws {
  let fixture = try CodexCommandFixture()
  defer { fixture.remove() }
  // Codex is available only through bash's startup file, not the zsh environment.
  try "export PATH=/usr/bin:/bin\n".write(
    to: fixture.root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
  let bashrc = fixture.root.appendingPathComponent(".bashrc")
  try "export PATH='\(fixture.root.path)':/usr/bin:/bin\n".write(
    to: bashrc, atomically: true, encoding: .utf8)
  let command = try CodexResume.command(
    directory: fixture.root.path, mode: .latest, launcher: fixture.launcher.path)
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/bin/bash")
  process.arguments = [
    "--noprofile", "--rcfile", bashrc.path, "-ic", command + "; printf 'RETURNED_TO_SHELL\\n'",
  ]
  var environment = ProcessInfo.processInfo.environment
  environment["ZDOTDIR"] = fixture.root.path
  process.environment = environment
  process.standardInput = FileHandle.nullDevice
  let output = Pipe()
  process.standardOutput = output
  process.standardError = output
  try process.run()
  let data = output.fileHandleForReading.readDataToEndOfFile()
  process.waitUntilExit()
  #expect(String(decoding: data, as: UTF8.self).contains("ARG=--last"))
}

// A lost quote or a missing --cd would execute the marker or select another project's session.
@Test func codexResumePinsTheDirectoryAndKeepsShellMetacharactersLiteral() throws {
  let fixture = try CodexCommandFixture()
  defer { fixture.remove() }
  let project = fixture.root.appendingPathComponent("프로젝트 ' $(touch CHOP_INJECTION)")
  try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
  let result = try fixture.run(directory: project, mode: .latest)
  #expect(result.status == 0)
  #expect(result.output.contains("CWD=\(project.path)\n"))
  #expect(result.output.contains("ARG=resume\nARG=--last\nARG=--cd\nARG=\(project.path)\n"))
  #expect(
    !FileManager.default.fileExists(atPath: project.appendingPathComponent("CHOP_INJECTION").path))
  #expect(result.output.contains("RETURNED_TO_SHELL"))
}

// Accidentally keeping --last would bypass the user's requested session picker.
@Test func codexResumePickerLeavesSelectionToCodex() throws {
  let fixture = try CodexCommandFixture()
  defer { fixture.remove() }
  let result = try fixture.run(directory: fixture.root, mode: .choose)
  #expect(result.output.contains("ARG=resume\nARG=--cd\nARG=\(fixture.root.path)\n"))
  #expect(!result.output.contains("ARG=--last"))
}

// A failed/missing CLI must retain its diagnostic and still reach the fallback shell.
@Test func codexResumeReturnsToTheShellAfterFailureOrMissingInstallation() throws {
  let fixture = try CodexCommandFixture()
  defer { fixture.remove() }
  try "#!/bin/sh\nprintf 'CODEX_FAILURE\\n' >&2\nexit 17\n".write(
    to: fixture.codex, atomically: true, encoding: .utf8)
  try fixture.makeExecutable(fixture.codex)
  let failed = try fixture.run(directory: fixture.root, mode: .latest)
  #expect(failed.output.contains("CODEX_FAILURE"))
  #expect(failed.output.contains("RETURNED_TO_SHELL"))
  try FileManager.default.removeItem(at: fixture.codex)
  let missing = try fixture.run(directory: fixture.root, mode: .latest)
  #expect(missing.output.contains("Codex를 찾지 못했어요"))
  #expect(missing.output.contains("RETURNED_TO_SHELL"))
}

@Test func codexResumeRejectsMissingDirectoriesAndInvalidLaunchersBeforeLaunch() throws {
  let fixture = try CodexCommandFixture()
  defer { fixture.remove() }
  #expect(throws: CodexResume.Failure.invalidDirectory) {
    try CodexResume.command(
      directory: fixture.root.appendingPathComponent("missing").path,
      mode: .latest, launcher: fixture.launcher.path)
  }
  #expect(throws: CodexResume.Failure.invalidDirectory) {
    try CodexResume.command(
      directory: "relative/path", mode: .latest, launcher: fixture.launcher.path)
  }
  #expect(throws: CodexResume.Failure.invalidLauncher) {
    try CodexResume.command(
      directory: fixture.root.path, mode: .latest, launcher: "/missing-launcher")
  }
}

private struct CodexCommandFixture {
  let root: URL
  let codex: URL
  let launcher: URL

  init() throws {
    root = FileManager.default.temporaryDirectory.appendingPathComponent("chop-codex-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    codex = root.appendingPathComponent("codex")
    launcher = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(
        "Resources/codex-resume.sh")
    try "#!/bin/sh\nprintf 'CWD=%s\\n' \"$PWD\"\nprintf 'ARG=%s\\n' \"$@\"\n".write(
      to: codex, atomically: true, encoding: .utf8)
    try makeExecutable(codex)
    // Isolate startup files and keep a real installed Codex out of these execution tests.
    try "export PATH='\(root.path)':/usr/bin:/bin\n".write(
      to: root.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
  }

  func makeExecutable(_ file: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
  }

  func run(directory: URL, mode: CodexResume.Mode) throws -> (output: String, status: Int32) {
    let command = try CodexResume.command(
      directory: directory.path, mode: mode, launcher: launcher.path)
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/zsh")
    process.arguments = ["-d", "-ic", command + "; printf 'RETURNED_TO_SHELL\\n'"]
    var environment = ProcessInfo.processInfo.environment
    environment["ZDOTDIR"] = root.path
    process.environment = environment
    process.currentDirectoryURL = root
    process.standardInput = FileHandle.nullDevice
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), process.terminationStatus)
  }

  func remove() { try? FileManager.default.removeItem(at: root) }
}
