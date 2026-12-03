import AppKit
import ChopCore
import Testing
import WebKit

@testable import Chop

@MainActor
@Test func mobileWebListsBeforeOpeningAndKeepsSearchAndRowsDuringUpdates() async throws {
  _ = NSApplication.shared
  let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent()
  let suite = "com.safethecode.chop.mobile-web.\(UUID())"
  let defaults = try #require(UserDefaults(suiteName: suite))
  defer { defaults.removePersistentDomain(forName: suite) }
  let id = UUID()
  let otherID = UUID()
  func descriptor(_ state: String, _ status: String, terminalID: UUID? = nil) -> MobileTerminal {
    MobileTerminal(
      id: terminalID ?? id, project: "프로젝트 하나".decomposedStringWithCanonicalMapping,
      projectDirectory: "/tmp/프로젝트 하나".decomposedStringWithCanonicalMapping,
      name: terminalID == nil ? "모바일 작업" : "다른 작업",
      directory: "/tmp/프로젝트 하나".decomposedStringWithCanonicalMapping, title: "작업 제목", state: state,
      status: status, detail: "")
  }
  var catalog = [descriptor("idle", "대기 중")]
  var output = "<script>window.mobileInjected=true</script>"
  var inputs: [MobileInput] = []
  let server = try MobileAccessServer(
    resources: root.appendingPathComponent("Resources/MobileWeb"), defaults: defaults,
    catalog: { catalog }, screen: { $0 == id ? output : nil },
    input: {
      inputs.append($0)
      output = $0.text ?? "키 입력"
    })
  defer { server.stop() }
  try server.start(address: .init(address: "127.0.0.1", mask: "255.0.0.0"), port: 0)
  let readyDeadline = ContinuousClock.now.advanced(by: .seconds(10))
  while server.pairingURL == nil, ContinuousClock.now < readyDeadline {
    try await Task.sleep(for: .milliseconds(20))
  }
  let url = try #require(server.pairingURL)
  let configuration = WKWebViewConfiguration()
  configuration.websiteDataStore = .nonPersistent()
  let web = WKWebView(
    frame: NSRect(x: 0, y: 0, width: 375, height: 640), configuration: configuration)
  let window = NSWindow(contentRect: web.frame, styleMask: [], backing: .buffered, defer: false)
  window.contentView = web
  window.orderFront(nil)
  defer {
    web.stopLoading()
    window.orderOut(nil)
  }
  func script(_ code: String) async throws -> String {
    try await withCheckedThrowingContinuation { continuation in
      web.evaluateJavaScript(code) { value, error in
        if let error {
          continuation.resume(throwing: error)
        } else {
          continuation.resume(returning: String(describing: value ?? ""))
        }
      }
    }
  }
  func wait(_ expression: String, _ expected: String) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(10))
    while ContinuousClock.now < deadline {
      if (try? await script(expression)) == expected { return }
      try await Task.sleep(for: .milliseconds(30))
    }
    let actual = try await script(expression)
    try #require(actual == expected, "\(expression)")
  }
  web.load(URLRequest(url: url))
  try await wait("document.querySelectorAll('.terminal-row').length", "1")
  #expect(try await script("document.getElementById('terminal-screen').hidden") == "1")
  _ = try await script(
    "document.getElementById('search').value='프로젝트 하나'; document.getElementById('search').dispatchEvent(new Event('input')); window.mobileRow=document.querySelector('.terminal-row'); window.mobileRow.focus(); 'ready'"
  )
  #expect(try await script("document.querySelectorAll('.terminal-row').length") == "1")
  catalog = [descriptor("working", "작업 중")]
  try await wait("document.querySelector('.terminal-row .status')?.textContent", "작업 중")
  #expect(
    try await script(
      "window.mobileRow===document.querySelector('.terminal-row') && document.activeElement===window.mobileRow"
    ) == "1")
  _ = try await script("window.mobileRow.click(); 'opened'")
  try await wait("document.getElementById('output').textContent", output)
  #expect(try await script("typeof window.mobileInjected") == "undefined")
  _ = try await script(
    "document.getElementById('message').value='모바일 한글 질문'; document.getElementById('message').dispatchEvent(new Event('input')); document.getElementById('composer').requestSubmit(); 'sent'"
  )
  try await wait("document.getElementById('output').textContent", "모바일 한글 질문")
  #expect(inputs.count == 1 && inputs.first?.terminalID == id && inputs.first?.submit == true)
  _ = try await script(
    """
    window.mobileFetch = window.fetch; window.mobileTimeout = window.setTimeout;
    window.fetch = (path, options) => path === '/api/input'
      ? new Promise((resolve, reject) => {
        window.mobileTimedOutRequest = JSON.parse(options.body);
        options.signal.addEventListener('abort', () => reject(new Error('timeout')));
      }) : window.mobileFetch(path, options);
    window.setTimeout = (callback, delay, ...args) => window.mobileTimeout(callback, delay === 10000 ? 80 : delay, ...args);
    document.getElementById('message').value = '응답 지연 검사';
    document.getElementById('composer').requestSubmit(); 'waiting'
    """)
  try await wait("document.getElementById('terminal-error').textContent.includes('전송 결과')", "1")
  #expect(try await script("document.getElementById('send').disabled") == "0")
  #expect(inputs.count == 1)
  let retryID = try await script("window.mobileTimedOutRequest.requestID")
  _ = try await script(
    "window.fetch = window.mobileFetch; window.setTimeout = window.mobileTimeout; document.getElementById('composer').requestSubmit(); 'retried'"
  )
  try await wait("document.getElementById('output').textContent", "응답 지연 검사")
  #expect(inputs.count == 2 && inputs.last?.requestID.uuidString.lowercased() == retryID)
  catalog.append(descriptor("idle", "대기 중", terminalID: otherID))
  try await wait("document.querySelectorAll('.terminal-row').length", "2")
  _ = try await script(
    """
    window.fetch = (path, options) => path === '/api/input'
      ? new Promise((resolve, reject) => { window.mobileReject = reject; }) : window.mobileFetch(path, options);
    document.getElementById('message').value = '다른 터미널에 표시하지 않을 오류';
    document.getElementById('composer').requestSubmit();
    showList(); openTerminal('\(otherID.uuidString)'); 'switched'
    """)
  try await wait("document.getElementById('terminal-name').textContent", "다른 작업")
  try await wait("document.getElementById('connection').textContent", "연결됨")
  _ = try await script("window.mobileReject(new Error('failed')); 'rejected'")
  try await wait("!busy", "1")
  #expect(try await script("document.getElementById('terminal-error').hidden") == "1")
  #expect(inputs.count == 2)
  _ = try await script("window.fetch = window.mobileFetch; 'restored'")
  catalog = Array(repeating: descriptor("idle", "대기 중", terminalID: otherID), count: 2000)
  try await wait("document.getElementById('connection-error').textContent.includes('새로고침')", "1")
  _ = try await script("showList(); 'reconnecting'")
  try await wait("document.getElementById('connection-error').textContent.includes('새로고침')", "1")
  catalog = [descriptor("idle", "대기 중", terminalID: otherID)]
  _ = try await script("showList(); openTerminal('\(otherID.uuidString)'); 'restored'")
  try await wait("document.getElementById('connection').textContent", "연결됨")
  catalog = []
  try await wait("document.getElementById('terminal-error').hidden", "0")
  #expect(try await script("document.getElementById('send').disabled") == "1")
  server.revokeAll()
  _ = try await script("document.getElementById('back').click(); 'back'")
  try await wait("document.getElementById('pair-screen').hidden", "0")
  let nextCode = try #require(server.authorization.pairing?.code)
  _ = try await script(
    "window.fetch = window.mobileFetch; document.getElementById('pair-code').value='\(nextCode)'; document.getElementById('pair-form').requestSubmit(); 'paired'"
  )
  try await wait("document.getElementById('app').hidden", "0")
  _ = try await script(
    """
    window.fetch = (path, options) => path === '/api/disconnect'
      ? new Promise((resolve, reject) => {
        options.signal.addEventListener('abort', () => reject(new Error('timeout')));
      }) : window.mobileFetch(path, options);
    window.setTimeout = (callback, delay, ...args) => window.mobileTimeout(callback, delay === 10000 ? 80 : delay, ...args);
    document.getElementById('disconnect').click(); 'disconnected'
    """)
  #expect(try await script("document.getElementById('pair-screen').hidden") == "0")
  #expect(try await script("localStorage.getItem('chop.mobile.token') === null") == "1")
}
