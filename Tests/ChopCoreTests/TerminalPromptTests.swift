import Darwin
import Foundation
import Testing

@testable import ChopCore

@Test func codexResumeRecognizesAnUnintegratedBashPromptButNotStartupOrAJob() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent("chop-prompt-\(UUID())")
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let startup = root.appendingPathComponent("bashrc")
  try """
  printf '%s' "$$" > '\(root.path)/pid'
  while [[ ! -f '\(root.path)/ready' ]]; do /bin/sleep 0.02; done
  PS1='READY> '
  """.write(to: startup, atomically: true, encoding: .utf8)
  let script = """
    import os, pty, select, sys, signal
    pid, fd = pty.fork()
    if pid == 0:
        os.execv('/bin/bash', ['bash', '--noprofile', '--rcfile', sys.argv[1], '-i'])
    try:
        while True:
            readable, _, _ = select.select([fd, 0], [], [], 0.1)
            if fd in readable:
                try: data = os.read(fd, 4096)
                except OSError: break
                if not data: break
                os.write(1, data)
            if 0 in readable:
                data = os.read(0, 4096)
                if not data: break
                os.write(fd, data)
    finally:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    """
  let process = Process()
  process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
  process.arguments = ["-u", "-c", script, startup.path]
  let input = Pipe()
  let output = Pipe()
  process.standardInput = input
  process.standardOutput = output
  process.standardError = output
  try process.run()
  defer {
    try? input.fileHandleForWriting.close()
    process.waitUntilExit()
  }
  func wait(_ condition: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(3)
    repeat {
      if condition() { return true }
      Thread.sleep(forTimeInterval: 0.02)
    } while Date() < end
    return false
  }
  let pidFile = root.appendingPathComponent("pid")
  #expect(wait { FileManager.default.fileExists(atPath: pidFile.path) })
  let pid = try #require(Int32(String(contentsOf: pidFile, encoding: .utf8)))
  #expect(!TerminalPrompt.isReady(pid: pid))
  try Data().write(to: root.appendingPathComponent("ready"))
  #expect(wait { TerminalPrompt.isReady(pid: pid) })
  try input.fileHandleForWriting.write(
    contentsOf: Data("printf ready > '\(root.path)/job'; /bin/sleep 10\n".utf8))
  #expect(wait { FileManager.default.fileExists(atPath: root.appendingPathComponent("job").path) })
  #expect(wait { !TerminalPrompt.isReady(pid: pid) })
  try input.fileHandleForWriting.write(contentsOf: Data([3]))
  #expect(wait { TerminalPrompt.isReady(pid: pid) })
}
