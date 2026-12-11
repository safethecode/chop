import Foundation

public enum CodexResume {
  public enum Mode: Sendable { case latest, choose }

  public enum Failure: Error, Equatable, LocalizedError {
    case invalidDirectory, invalidShell, noSpace, webPane

    public var errorDescription: String? {
      switch self {
      case .invalidDirectory: "작업 폴더를 열 수 없어요. 폴더가 있는지 확인해 주세요."
      case .invalidShell: "기본 셸을 찾지 못했어요. 셸 설정을 확인해 주세요."
      case .noSpace: "Codex를 열 칸이 없어요. 사용하지 않는 칸을 닫아 주세요."
      case .webPane: "터미널 칸을 선택한 뒤 Codex를 이어가 주세요."
      }
    }
  }

  /// A fixed bootstrap uses the login environment; no saved text is evaluated as shell code.
  public static func command(directory: String, mode: Mode, shell: String) throws -> String {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard validPath(directory),
      manager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
      manager.isReadableFile(atPath: directory), manager.isExecutableFile(atPath: directory)
    else { throw Failure.invalidDirectory }
    guard validPath(shell), manager.fileExists(atPath: shell, isDirectory: &isDirectory),
      !isDirectory.boolValue, manager.isExecutableFile(atPath: shell)
    else { throw Failure.invalidShell }
    let latest = mode == .latest ? " --last" : ""
    let script = """
      if builtin cd -- \(quote(directory)); then
        if codex_path=$(builtin whence -p codex); then
          "$codex_path" resume\(latest) --cd \(quote(directory)) || :
        else
          builtin printf '%s\\n' 'Codex를 찾지 못했어요. 이 터미널에서 Codex 설치 경로를 확인해 주세요.'
        fi
      else
        builtin printf '%s\\n' '작업 폴더를 열 수 없어요. 폴더가 있는지 확인해 주세요.'
      fi
      exec \(quote(shell)) -l
      """
    return ["/bin/zsh", "-lic", script].map(quote).joined(separator: " ")
  }

  private static func validPath(_ value: String) -> Bool {
    value.hasPrefix("/") && value.utf8.count <= 4096
      && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }
  }

  private static func quote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
  }
}
