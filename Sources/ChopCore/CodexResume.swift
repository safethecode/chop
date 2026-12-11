import Foundation

public enum CodexResume {
  public enum Mode: Sendable { case latest, choose }

  public enum Failure: Error, Equatable, LocalizedError {
    case invalidDirectory, invalidLauncher, noSpace, webPane, inputChanged, shellNotReady

    public var errorDescription: String? {
      switch self {
      case .invalidDirectory: "작업 폴더를 열 수 없어요. 폴더가 있는지 확인해 주세요."
      case .invalidLauncher: "Codex를 준비하지 못했어요. Chop을 다시 빌드하거나 설치해 주세요."
      case .noSpace: "Codex를 열 칸이 없어요. 사용하지 않는 칸을 닫아 주세요."
      case .webPane: "터미널 칸을 선택한 뒤 Codex를 이어가 주세요."
      case .inputChanged: "입력 중인 내용이 있어요. 빈 칸에서 Codex를 이어가 주세요."
      case .shellNotReady: "셸을 준비하는 중이에요. 프롬프트가 나타난 뒤 다시 시도해 주세요."
      }
    }
  }

  /// Typed only at an untouched prompt. The normal shell keeps its environment and integration.
  public static func command(directory: String, mode: Mode, launcher: String) throws -> String {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard validPath(directory),
      manager.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue,
      manager.isReadableFile(atPath: directory), manager.isExecutableFile(atPath: directory)
    else { throw Failure.invalidDirectory }
    guard validPath(launcher), manager.fileExists(atPath: launcher, isDirectory: &isDirectory),
      !isDirectory.boolValue, manager.isReadableFile(atPath: launcher)
    else { throw Failure.invalidLauncher }
    let invocation = ["/bin/sh", launcher, directory, mode == .latest ? "latest" : "choose"]
      .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
      .joined(separator: " ")
    let folder = "'" + directory.replacingOccurrences(of: "'", with: "'\\''") + "'"
    return "cd " + folder + "; " + invocation
  }

  private static func validPath(_ value: String) -> Bool {
    value.hasPrefix("/") && value.utf8.count <= 4096
      && value.unicodeScalars.allSatisfy { $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) }
  }
}
