import CryptoKit
import Darwin
import Foundation
import Security

public struct MobileTerminal: Codable, Equatable, Sendable {
  public let id: UUID
  public let project: String
  public let projectDirectory: String
  public let name: String
  public let directory: String
  public let title: String
  public let state: String
  public let status: String
  public let detail: String

  public init(
    id: UUID, project: String, projectDirectory: String, name: String, directory: String,
    title: String, state: String, status: String, detail: String
  ) {
    self.id = id
    self.project = project
    self.projectDirectory = projectDirectory
    self.name = name
    self.directory = directory
    self.title = title
    self.state = state
    self.status = status
    self.detail = detail
  }
}

public enum MobileKey: String, Codable, Sendable { case enter, tab, escape, up, down, interrupt }

public struct MobileInput: Codable, Equatable, Sendable {
  public let requestID: UUID
  public let serverID: UUID
  public let terminalID: UUID
  public let text: String?
  public let key: MobileKey?
  public let submit: Bool

  public init(
    requestID: UUID, serverID: UUID, terminalID: UUID, text: String? = nil,
    key: MobileKey? = nil, submit: Bool = false
  ) {
    self.requestID = requestID
    self.serverID = serverID
    self.terminalID = terminalID
    self.text = text
    self.key = key
    self.submit = submit
  }

  public var isValid: Bool {
    if key != nil { return text == nil && !submit }
    guard let text, !text.isEmpty, text.utf8.count <= 8192 else { return false }
    return !text.unicodeScalars.contains {
      ($0.value < 32 && $0 != "\n" && $0 != "\t") || (127...159).contains($0.value)
    }
  }
}

/// Only hashes of device credentials are persisted. The QR ticket is short-lived and single-use.
public struct MobileAuthorization: Sendable {
  public struct Device: Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let expiresAt: Date
    fileprivate let digest: Data
  }

  public struct Pairing: Sendable {
    public let code: String
    public let expiresAt: Date
  }

  public enum Failure: Error { case randomUnavailable, invalidCode, deviceLimit }
  public private(set) var devices: [Device]
  public private(set) var pairing: Pairing?

  public init(savedDevices: Data? = nil, now: Date = Date()) {
    let decoded =
      savedDevices.flatMap {
        $0.count <= 16_384 ? try? JSONDecoder().decode([Device].self, from: $0) : nil
      } ?? []
    var seen = Set<UUID>()
    devices = Array(
      decoded.filter {
        $0.digest.count == 32 && $0.expiresAt > now && $0.createdAt <= now
          && $0.expiresAt.timeIntervalSince($0.createdAt) <= 604_800
          && !$0.name.isEmpty && $0.name.utf8.count <= 128 && seen.insert($0.id).inserted
      }.prefix(8))
  }

  public var savedDevices: Data? { try? JSONEncoder().encode(devices) }

  @discardableResult
  public mutating func makePairing(now: Date = Date()) throws -> Pairing {
    let pairing = Pairing(code: try Self.secret(), expiresAt: now.addingTimeInterval(300))
    self.pairing = pairing
    return pairing
  }

  public mutating func pair(code: String, name: String, now: Date = Date()) throws
    -> (token: String, device: Device)
  {
    guard let pairing, pairing.expiresAt > now, code.utf8.count == 43,
      Self.equal(Self.digest(code), Self.digest(pairing.code))
    else { throw Failure.invalidCode }
    devices.removeAll { $0.expiresAt <= now }
    guard devices.count < 8 else { throw Failure.deviceLimit }
    let token = try Self.secret()
    let clean = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let device = Device(
      id: UUID(), name: clean.isEmpty ? "휴대폰" : String(clean.prefix(32)), createdAt: now,
      expiresAt: now.addingTimeInterval(604_800), digest: Self.digest(token))
    devices.append(device)
    self.pairing = nil
    return (token, device)
  }

  public func authorize(_ token: String, now: Date = Date()) -> Device? {
    guard token.utf8.count == 43 else { return nil }
    let digest = Self.digest(token)
    return devices.first { $0.expiresAt > now && Self.equal($0.digest, digest) }
  }

  public func isAuthorized(_ id: UUID, now: Date = Date()) -> Bool {
    devices.contains { $0.id == id && $0.expiresAt > now }
  }

  public mutating func revokeAll() {
    devices.removeAll()
    pairing = nil
  }

  public mutating func revoke(_ id: UUID) { devices.removeAll { $0.id == id } }

  private static func secret() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw Failure.randomUnavailable
    }
    return Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  private static func digest(_ value: String) -> Data { Data(SHA256.hash(data: Data(value.utf8))) }
  private static func equal(_ first: Data, _ second: Data) -> Bool {
    guard first.count == second.count else { return false }
    return zip(first, second).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
  }
}

public struct MobileNetworkAddress: Equatable, Sendable {
  public let address: String
  public let mask: String

  public init(address: String, mask: String) {
    self.address = address
    self.mask = mask
  }

  public func contains(_ peer: String) -> Bool {
    guard let local = Self.number(address), let mask = Self.number(mask), mask != 0,
      let remote = Self.number(peer)
    else { return false }
    return local & mask == remote & mask
  }

  private static func number(_ value: String) -> UInt32? {
    var address = in_addr()
    guard value.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
    return UInt32(bigEndian: address.s_addr)
  }

  public static func localAddresses() -> [Self] {
    var pointer: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&pointer) == 0, let first = pointer else { return [] }
    defer { freeifaddrs(first) }
    var result: [Self] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let entry = cursor {
      defer { cursor = entry.pointee.ifa_next }
      let info = entry.pointee
      let name = String(cString: info.ifa_name)
      guard name.hasPrefix("en") || name.hasPrefix("bridge"),
        info.ifa_flags & UInt32(IFF_UP) != 0, info.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
        let address = info.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
        let mask = info.ifa_netmask
      else { continue }
      func text(_ value: UnsafeMutablePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard
          getnameinfo(
            value, socklen_t(value.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0,
            NI_NUMERICHOST) == 0
        else { return nil }
        return String(
          decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
      }
      guard let host = text(address), let netmask = text(mask), let numeric = number(host),
        numeric >> 24 == 10 || numeric >> 20 == 0xAC1 || numeric >> 16 == 0xC0A8,
        !result.contains(where: { $0.address == host })
      else { continue }
      result.append(Self(address: host, mask: netmask))
    }
    return result.sorted { $0.address < $1.address }
  }
}
