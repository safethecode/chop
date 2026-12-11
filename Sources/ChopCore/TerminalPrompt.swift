import Darwin
import Foundation

public enum TerminalPrompt {
  /// Conservative fallback for shells without OSC prompt marks. Never reads from the PTY.
  public static func isReady(pid: Int32) -> Bool {
    guard pid > 0 else { return false }
    if let process = information(pid), name(process) != "login" {
      return isReady(pid: pid, process: process)
    }
    // macOS login(1) may remain a privileged parent. Inspect only its single
    // immediate child, never arbitrary descendants of an active shell.
    var children = [Int32](repeating: 0, count: 2)
    let count = children.withUnsafeMutableBytes {
      proc_listchildpids(pid, $0.baseAddress, Int32($0.count))
    }
    guard count == 1, let child = information(children[0]), child.pbsd.pbi_ppid == UInt32(pid)
    else { return false }
    return isReady(pid: children[0], process: child)
  }

  private static func information(_ pid: Int32) -> proc_taskallinfo? {
    var value = proc_taskallinfo()
    let size = Int32(MemoryLayout.size(ofValue: value))
    return proc_pidinfo(pid, PROC_PIDTASKALLINFO, 0, &value, size) == size ? value : nil
  }

  private static func name(_ process: proc_taskallinfo) -> String {
    var value = process.pbsd.pbi_comm
    return withUnsafeBytes(of: &value) {
      String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
  }

  private static func isReady(pid: Int32, process: proc_taskallinfo) -> Bool {
    guard process.pbsd.pbi_uid == getuid(), process.ptinfo.pti_numrunning == 0,
      process.pbsd.pbi_pgid == UInt32(pid), process.pbsd.e_tpgid == process.pbsd.pbi_pgid
    else { return false }
    var info = process.pbsd
    var firstChild: Int32 = 0
    guard proc_listchildpids(pid, &firstChild, Int32(MemoryLayout.size(ofValue: firstChild))) == 0
    else { return false }
    let name = withUnsafeBytes(of: &info.pbi_comm) {
      String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
    guard
      ["bash", "zsh", "fish", "sh", "dash", "ksh", "csh", "tcsh", "nu", "elvish"]
        .contains(name)
    else { return false }
    var descriptor = vnode_fdinfowithpath()
    let descriptorSize = Int32(MemoryLayout.size(ofValue: descriptor))
    guard
      proc_pidfdinfo(pid, 0, PROC_PIDFDVNODEPATHINFO, &descriptor, descriptorSize) == descriptorSize
    else { return false }
    let path = withUnsafeBytes(of: &descriptor.pvip.vip_path) {
      String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
    }
    guard path.hasPrefix("/dev/tty") else { return false }
    let fd = open(path, O_RDONLY | O_NOCTTY | O_NONBLOCK)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var settings = termios()
    // Readline/ZLE wait with line buffering and echo disabled. Startup reads and
    // ordinary foreground commands retain canonical input or a different group.
    return tcgetattr(fd, &settings) == 0
      && settings.c_lflag & tcflag_t(ICANON | ECHO) == 0
  }
}
