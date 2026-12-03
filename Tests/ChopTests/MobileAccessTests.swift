import AppKit
import ChopCore
import CoreImage
import Testing

@testable import Chop

@MainActor
private func mobileWait(_ condition: () -> Bool) async throws {
  let deadline = ContinuousClock.now.advanced(by: .seconds(10))
  while !condition(), ContinuousClock.now < deadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  try #require(condition())
}

@MainActor
@Test func mobileServerAuthenticatesStreamsAndDeduplicatesInput() async throws {
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let suite = "com.safethecode.chop.mobile-test.\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let id = UUID()
  var output = "처음 출력 <script>문자열</script>"
  var calls: [MobileInput] = []
  let descriptor = MobileTerminal(
    id: id, project: "프로젝트", projectDirectory: "/tmp/project", name: "작업 터미널",
    directory: "/tmp/project", title: "현재 작업", state: "working", status: "작업 중", detail: "응답 작성")
  var descriptors = [descriptor]
  let server = try MobileAccessServer(
    resources: root.appendingPathComponent("Resources/MobileWeb"), defaults: defaults,
    catalog: { descriptors }, screen: { $0 == id ? output : nil },
    input: { value in
      guard value.terminalID == id else { throw MobileInputFailure.closed }
      calls.append(value)
      output = value.text ?? "키 입력"
    })
  defer { server.stop() }
  try server.start(address: .init(address: "127.0.0.1", mask: "255.0.0.0"), port: 0)
  try await mobileWait { if case .ready = server.state { true } else { false } }
  guard case .ready(let base) = server.state else { return }
  let session = URLSession(configuration: .ephemeral)
  defer { session.invalidateAndCancel() }
  func request(_ path: String, token: String? = nil, body: Data? = nil, origin: String? = nil)
    async throws -> (Int, Data)
  {
    var request = URLRequest(url: base.appendingPathComponent(path))
    request.timeoutInterval = 5
    if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
    if let origin { request.setValue(origin, forHTTPHeaderField: "Origin") }
    if let body {
      request.httpMethod = "POST"
      request.httpBody = body
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let (data, response) = try await session.data(for: request)
    return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
  }
  #expect(try await request("api/terminals").0 == 401)
  #expect(try await request("", origin: "https://foreign.example").0 == 403)
  let page = try await request("")
  #expect(page.0 == 200 && String(decoding: page.1, as: UTF8.self).contains("terminal-list"))
  let code = try #require(server.authorization.pairing?.code)
  let body = try JSONSerialization.data(withJSONObject: ["code": code, "name": "검사 휴대폰"])
  let paired = try await request("api/pair", body: body)
  let token = try #require(
    (JSONSerialization.jsonObject(with: paired.1) as? [String: String])?["token"])
  #expect(paired.0 == 200)
  #expect(try await request("api/pair", body: body).0 == 403)
  let catalog = try await request("api/terminals", token: token)
  #expect(catalog.0 == 200 && String(decoding: catalog.1, as: UTF8.self).contains("작업 터미널"))
  var streamRequest = URLRequest(
    url: base.appendingPathComponent("api/terminals/\(id.uuidString)/events"))
  streamRequest.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
  var received = ""
  let stream = Task { @MainActor in
    let (bytes, response) = try await session.bytes(for: streamRequest)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    for try await line in bytes.lines {
      received += line + "\n"
      if line.contains("expired") { break }
    }
  }
  defer { stream.cancel() }
  try await mobileWait { received.contains("처음 출력") }
  let catalogFrames = received.components(separatedBy: "event: terminals").count
  let outputFrames = received.components(separatedBy: "event: output").count
  try await Task.sleep(for: .milliseconds(1200))
  #expect(received.components(separatedBy: "event: terminals").count == catalogFrames)
  #expect(received.components(separatedBy: "event: output").count == outputFrames)
  let value = MobileInput(
    requestID: UUID(), serverID: server.serverID, terminalID: id, text: "모바일 입력", submit: true)
  let encoded = try JSONEncoder().encode(value)
  #expect(try await request("api/input", token: token, body: encoded).0 == 200)
  #expect(try await request("api/input", token: token, body: encoded).0 == 200)
  #expect(calls.count == 1)
  try await mobileWait { received.contains("모바일 입력") }
  let changed = MobileInput(
    requestID: value.requestID, serverID: server.serverID, terminalID: id, text: "다른 입력")
  #expect(
    try await request("api/input", token: token, body: JSONEncoder().encode(changed)).0 == 409)
  let missing = MobileInput(
    requestID: UUID(), serverID: server.serverID, terminalID: UUID(), key: .enter)
  #expect(
    try await request("api/input", token: token, body: JSONEncoder().encode(missing)).0 == 404)
  let stale = MobileInput(requestID: UUID(), serverID: UUID(), terminalID: id, text: "이전 연결")
  #expect(try await request("api/input", token: token, body: JSONEncoder().encode(stale)).0 == 409)
  #expect(calls == [value])
  server.revokeAll()
  output = "접근 해제 후 출력"
  try await mobileWait { received.contains("expired") }
  #expect(!received.contains(output))
  #expect(try await request("api/terminals", token: token).0 == 401)
  let nextCode = try #require(server.authorization.pairing?.code)
  let nextPair = try await request(
    "api/pair", body: JSONSerialization.data(withJSONObject: ["code": nextCode, "name": "다시 연결"]))
  let nextToken = try #require(
    (JSONSerialization.jsonObject(with: nextPair.1) as? [String: String])?["token"])
  descriptors = Array(repeating: descriptor, count: 2000)
  let tooLarge = try await request("api/terminals", token: nextToken)
  #expect(tooLarge.0 == 413 && String(decoding: tooLarge.1, as: UTF8.self).contains("새로고침"))
  #expect(try await request("api/events", token: nextToken).0 == 413)
  descriptors = [descriptor]
  #expect(try await request("api/terminals", token: nextToken).0 == 200)
  #expect(try await request("api/disconnect", token: nextToken, body: Data("{}".utf8)).0 == 200)
  #expect(try await request("api/terminals", token: nextToken).0 == 401)
}

@MainActor
@Test func mobileInputUsesTheExistingPTYAndLeavesDesktopCompositionAndClipboardAlone() async throws
{
  _ = NSApplication.shared
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let first = directory.appendingPathComponent("프로젝트 하나")
  let second = directory.appendingPathComponent("프로젝트 둘")
  for path in [first, second] {
    try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
  }
  defer { try? FileManager.default.removeItem(at: directory) }
  let script = directory.appendingPathComponent("terminal.py")
  try #"""
  import os,tty
  from pathlib import Path
  tty.setraw(0)
  os.write(1,b'\x1b[?2004h  READY\r\n')
  while True:
    data=os.read(0,8192)
    with open(Path.cwd()/'input.bin','ab') as file: file.write(data)
    os.write(1,('\r\nRECEIVED:'+data.hex()+'\r\n').encode())
  """#.write(to: script, atomically: true, encoding: .utf8)
  let quote = "'" + script.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
  var clipboardReads = 0
  let engine = TerminalEngine(
    clipboard: {
      clipboardReads += 1
      return nil
    }, command: "/usr/bin/python3 -u \(quote)")
  try engine.start(
    resources: root.appendingPathComponent("build/release/Chop.app/Contents/Resources"))
  let suite = "com.safethecode.chop.mobile-pty.\(UUID())"
  let manager = WorkspaceWindowManager(
    engine: engine, clearDefaultsForWindow: { _ in },
    defaultsForWindow: { UserDefaults(suiteName: suite + $0.uuidString)! })
  defer {
    let ids = Array(manager.windows.keys)
    manager.shutdown()
    engine.shutdown()
    for id in ids { UserDefaults.standard.removePersistentDomain(forName: suite + id.uuidString) }
  }
  let one = manager.open(directory: first.path)
  let two = manager.open(directory: second.path)
  let terminal = try #require(one.workspace.focusedPane.terminal)
  let other = try #require(two.workspace.focusedPane.terminal)
  try await mobileWait {
    terminal.mobileOutput()?.contains("READY") == true
      && other.mobileOutput()?.contains("READY") == true
  }
  let initialScreen = try #require(terminal.mobileOutput())
  #expect(initialScreen.contains("  READY"))
  #expect(initialScreen.last?.isWhitespace == false)
  let longScreen = String(repeating: "한글🙂", count: 5000)
  let suffix = longScreen.withCString {
    TerminalView.screenSuffix($0, count: longScreen.utf8.count)
  }
  #expect(suffix.utf8.count <= 32_768 && !suffix.contains("\u{fffd}"))
  #expect(longScreen.hasSuffix(suffix))
  if let path = ProcessInfo.processInfo.environment["CHOP_MOBILE_UI_FIXTURE"] {
    try await mobileUIFixture(
      at: URL(fileURLWithPath: path), root: root, manager: manager, one: one, two: two)
    return
  }
  let pid = terminal.childPID
  let descriptors = manager.mobileTerminals()
  #expect(descriptors.count == 2 && Set(descriptors.map(\.id)).count == 2)
  #expect(descriptors.map(\.project) == ["프로젝트 하나", "프로젝트 둘"])
  #expect(manager.mobileTerminal(terminal.activityID) === terminal)
  let text = "한글 입력\n두 번째 줄"
  let value = MobileInput(
    requestID: UUID(), serverID: UUID(), terminalID: terminal.activityID, text: text, submit: true)
  terminal.setMarkedText(
    "조합 중", selectedRange: NSRange(location: 0, length: 0),
    replacementRange: NSRange(location: NSNotFound, length: 0))
  #expect(throws: MobileInputFailure.busy) { try terminal.receiveMobileInput(value) }
  #expect(terminal.hasMarkedText())
  terminal.unmarkText()
  try terminal.receiveMobileInput(value)
  try terminal.receiveMobileInput(
    .init(requestID: UUID(), serverID: UUID(), terminalID: terminal.activityID, key: .interrupt))
  let log = first.appendingPathComponent("input.bin")
  try await mobileWait { (try? Data(contentsOf: log))?.last == 3 }
  let bytes = try Data(contentsOf: log)
  #expect(bytes.range(of: Data("\u{1b}[200~".utf8)) != nil)
  #expect(bytes.range(of: Data("\u{1b}[201~\r".utf8)) != nil)
  #expect(bytes.range(of: Data("한글 입력".utf8)) != nil)
  #expect(bytes.range(of: Data("두 번째 줄".utf8)) != nil)
  #expect(!FileManager.default.fileExists(atPath: second.appendingPathComponent("input.bin").path))
  #expect(terminal.childPID == pid && clipboardReads == 0)
  terminal.close()
  #expect(throws: MobileInputFailure.closed) { try terminal.receiveMobileInput(value) }
}

@MainActor
@Test func mobilePairingQRCodeRetainsItsAddressAndSingleUseTicket() throws {
  let url = try #require(
    URL(string: "http://192.168.1.20:8787#pair=abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG"))
  let image = try #require(MobileAccessController.qrImage(url))
  let bitmap = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
  let detector = try #require(
    CIDetector(
      ofType: CIDetectorTypeQRCode, context: nil,
      options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
  let codes = detector.features(in: CIImage(cgImage: bitmap)).compactMap {
    ($0 as? CIQRCodeFeature)?.messageString
  }
  #expect(codes == [url.absoluteString])
}

@MainActor
private func mobileUIFixture(
  at directory: URL, root: URL, manager: WorkspaceWindowManager, one: WorkspaceWindowController,
  two: WorkspaceWindowController
) async throws {
  try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  NSApp.setActivationPolicy(.regular)
  for window in [one, two] {
    for _ in 0..<3 { window.workspace.addTerminal() }
  }
  let names = ["모바일 연결 구현", "파일 검색 개선", "화면 검토", "긴 작업 이름과 경로 확인용 터미널"]
  let states = ["working", "blocked", "done", "idle"]
  for window in [one, two] {
    for (index, id) in window.workspace.layout.paneIDs.enumerated() {
      guard let pane = window.workspace.panes[id], let terminal = pane.terminal else { continue }
      pane.name = names[index % 4]
      terminal.receiveProgramStatus("state=\(states[index % 4]):app=codex")
    }
  }
  let suite = "com.safethecode.chop.mobile-ui.\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let controller = try MobileAccessController(
    manager: manager, resources: root.appendingPathComponent("Resources/MobileWeb"),
    defaults: defaults, addresses: { [.init(address: "127.0.0.1", mask: "255.0.0.0")] })
  defer { controller.shutdown() }
  try controller.server.start(address: .init(address: "127.0.0.1", mask: "255.0.0.0"), port: 0)
  try await mobileWait { if case .ready = controller.server.state { true } else { false } }
  controller.showWindow(nil)
  let link = try #require(controller.server.pairingURL)
  try link.absoluteString.write(
    to: directory.appendingPathComponent("link"), atomically: true, encoding: .utf8)
  try FileManager.default.setAttributes(
    [.posixPermissions: 0o600], ofItemAtPath: directory.appendingPathComponent("link").path)
  let deadline = ContinuousClock.now.advanced(by: .seconds(1800))
  var revoked = false
  var closed = false
  while ContinuousClock.now < deadline,
    !FileManager.default.fileExists(atPath: directory.appendingPathComponent("stop").path)
  {
    if !revoked,
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("revoke").path)
    {
      controller.server.revokeAll()
      revoked = true
    }
    if !closed,
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("close").path)
    {
      if let id = one.workspace.layout.paneIDs.first { one.workspace.panes[id]?.terminal?.close() }
      closed = true
    }
    try await Task.sleep(for: .milliseconds(100))
  }
}
