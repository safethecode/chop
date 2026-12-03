import Foundation
import Testing

@testable import ChopCore

@Test func mobilePairingIsSingleUseExpiresAndPersistsOnlyDeviceHashes() throws {
  let now = Date(timeIntervalSince1970: 1_800_000_000)
  var auth = MobileAuthorization(now: now)
  let pairing = try auth.makePairing(now: now)
  #expect(pairing.code.count == 43)
  #expect(throws: MobileAuthorization.Failure.invalidCode) {
    try auth.pair(code: pairing.code, name: "휴대폰", now: now.addingTimeInterval(301))
  }
  let result = try auth.pair(code: pairing.code, name: "내 휴대폰", now: now)
  #expect(auth.authorize(result.token, now: now)?.id == result.device.id)
  #expect(auth.authorize(String(repeating: "a", count: 43), now: now) == nil)
  #expect(throws: MobileAuthorization.Failure.invalidCode) {
    try auth.pair(code: pairing.code, name: "다른 기기", now: now)
  }
  let saved = try #require(auth.savedDevices)
  #expect(!String(decoding: saved, as: UTF8.self).contains(result.token))
  var restored = MobileAuthorization(savedDevices: saved, now: now)
  #expect(restored.authorize(result.token, now: now)?.name == "내 휴대폰")
  #expect(restored.authorize(result.token, now: now.addingTimeInterval(604_801)) == nil)
  restored.revoke(result.device.id)
  #expect(restored.authorize(result.token, now: now) == nil)
  #expect(MobileAuthorization(savedDevices: Data("invalid".utf8)).devices.isEmpty)
}

@Test func mobilePairingLimitsDevicesAndRevokesOutstandingCodes() throws {
  var auth = MobileAuthorization()
  for _ in 0..<8 {
    let pairing = try auth.makePairing()
    _ = try auth.pair(code: pairing.code, name: "휴대폰")
  }
  let pairing = try auth.makePairing()
  #expect(throws: MobileAuthorization.Failure.deviceLimit) {
    try auth.pair(code: pairing.code, name: "추가 기기")
  }
  auth.revokeAll()
  #expect(auth.devices.isEmpty)
  #expect(throws: MobileAuthorization.Failure.invalidCode) {
    try auth.pair(code: pairing.code, name: "이전 코드")
  }
}

@Test func mobileHTTPWaitsForCompleteFramesAndRejectsAmbiguousRequests() {
  let body = Data("{\"text\":\"한글\"}".utf8)
  let packet =
    Data(
      "POST /api/input HTTP/1.1\r\nHost: 127.0.0.1:8787\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n\r\n"
        .utf8) + body
  for length in 0..<packet.count {
    if case .incomplete = MobileHTTP.parse(packet.prefix(length)) {
    } else {
      Issue.record("A partial request must not run: \(length)")
    }
  }
  if case .complete(let request) = MobileHTTP.parse(packet) {
    #expect(request.body == body && request.path == "/api/input")
  } else {
    Issue.record("A complete request must be parsed")
  }
  for head in [
    "GET / HTTP/1.1\r\nHost: local\r\nHost: other\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: local\r\nTransfer-Encoding: chunked\r\n\r\n",
    "GET //other HTTP/1.1\r\nHost: local\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: local\r\nContent-Length: 1\r\n\r\nx",
    "POST / HTTP/1.1\r\nHost: local\r\nContent-Type: application/json\r\nContent-Length: 999999\r\n\r\n",
    "GET / HTTP/1.1\r\nHost: local\r\n\r\nGET / HTTP/1.1\r\nHost: local\r\n\r\n",
  ] {
    if case .invalid = MobileHTTP.parse(Data(head.utf8)) {} else { Issue.record("\(head)") }
  }
  if case .invalid(431) = MobileHTTP.parse(Data(repeating: 65, count: 16_385)) {
  } else {
    Issue.record("Headers need a size limit")
  }
  let head = "GET / HTTP/1.1\r\nHost: local\r\nX-Padding: "
  let maximum = Data((head + String(repeating: "a", count: 16_384 - head.utf8.count)).utf8)
  let terminator = Data("\r\n\r\n".utf8)
  for split in 1...3 {
    if case .incomplete = MobileHTTP.parse(maximum + terminator.prefix(split)) {
    } else {
      Issue.record("A split terminator must not count as header bytes")
    }
  }
  if case .complete = MobileHTTP.parse(maximum + terminator) {
  } else {
    Issue.record("The maximum-size header must be accepted")
  }
}

@Test func mobileInputAndNetworkScopeRejectControlsAndOtherSubnets() {
  let server = UUID()
  let terminal = UUID()
  func input(_ text: String) -> MobileInput {
    MobileInput(requestID: UUID(), serverID: server, terminalID: terminal, text: text, submit: true)
  }
  #expect(input("한글 입력\n두 번째 줄\t내용").isValid)
  for text in ["", "\0", "\u{1b}[31m", "\r", "\u{7f}", String(repeating: "a", count: 8193)] {
    #expect(!input(text).isValid)
  }
  #expect(
    MobileInput(requestID: UUID(), serverID: server, terminalID: terminal, key: .interrupt).isValid)
  #expect(
    !MobileInput(requestID: UUID(), serverID: server, terminalID: terminal, text: "a", key: .enter)
      .isValid)
  let network = MobileNetworkAddress(address: "192.168.1.2", mask: "255.255.255.0")
  #expect(network.contains("192.168.1.44"))
  #expect(!network.contains("192.168.2.44"))
  #expect(!network.contains("8.8.8.8"))
  #expect(!network.contains("invalid"))
  #expect(!MobileNetworkAddress(address: "192.168.1.2", mask: "0.0.0.0").contains("8.8.8.8"))
}
