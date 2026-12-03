import Foundation

public struct MobileHTTPRequest: Sendable {
  public let method: String
  public let path: String
  public let headers: [String: String]
  public let body: Data
}

public enum MobileHTTPParseResult: Sendable {
  case incomplete
  case invalid(Int)
  case complete(MobileHTTPRequest)
}

public enum MobileHTTP {
  public static func parse(_ bytes: Data) -> MobileHTTPParseResult {
    guard let boundary = bytes.range(of: Data("\r\n\r\n".utf8)) else {
      let terminator = Data("\r\n\r\n".utf8)
      let partial = (1...3).reversed().first { bytes.suffix($0) == terminator.prefix($0) } ?? 0
      return bytes.count - partial > 16_384 ? .invalid(431) : .incomplete
    }
    guard boundary.lowerBound <= 16_384,
      let head = String(data: bytes[..<boundary.lowerBound], encoding: .utf8)
    else { return .invalid(431) }
    let lines = head.components(separatedBy: "\r\n")
    let first = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: false)
    guard first.count == 3, ["GET", "POST"].contains(first[0]), first[2] == "HTTP/1.1",
      first[1].hasPrefix("/"), !first[1].hasPrefix("//"),
      first[1].utf8.allSatisfy({ (33...126).contains($0) && $0 != 35 })
    else { return .invalid(400) }
    var headers: [String: String] = [:]
    for line in lines.dropFirst() {
      guard let colon = line.firstIndex(of: ":") else { return .invalid(400) }
      let name = line[..<colon].lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty,
        name.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
        !value.unicodeScalars.contains(where: { ($0.value < 32 && $0 != "\t") || $0.value == 127 }),
        headers[name] == nil
      else { return .invalid(400) }
      headers[name] = value
    }
    guard headers["host"] != nil, headers["transfer-encoding"] == nil else { return .invalid(400) }
    let rawLength = headers["content-length"] ?? "0"
    guard !rawLength.isEmpty, rawLength.utf8.allSatisfy({ (48...57).contains($0) }),
      let length = Int(rawLength), length <= 65_536
    else { return .invalid(413) }
    guard first[0] != "GET" || length == 0 else { return .invalid(400) }
    if first[0] == "POST" {
      guard headers["content-length"] != nil,
        headers["content-type"]?.split(separator: ";").first?.lowercased() == "application/json"
      else { return .invalid(400) }
    }
    let end = boundary.upperBound + length
    guard bytes.count >= end else { return .incomplete }
    guard bytes.count == end else { return .invalid(400) }
    return .complete(
      MobileHTTPRequest(
        method: String(first[0]), path: String(first[1]), headers: headers,
        body: Data(bytes[boundary.upperBound..<end])))
  }

  public static func response(
    status: Int, type: String = "application/json; charset=utf-8", body: Data
  ) -> Data {
    let reason: String =
      switch status {
      case 200: "OK"
      case 400: "Bad Request"
      case 401: "Unauthorized"
      case 403: "Forbidden"
      case 404: "Not Found"
      case 409: "Conflict"
      case 410: "Gone"
      case 413: "Content Too Large"
      case 429: "Too Many Requests"
      case 431: "Request Header Fields Too Large"
      default: "Service Unavailable"
      }
    let head =
      "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
      + securityHeaders + "\r\n"
    return Data(head.utf8) + body
  }

  public static let securityHeaders =
    "Cache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'\r\n"
}
