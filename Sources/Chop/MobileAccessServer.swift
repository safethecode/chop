import ChopCore
import Foundation
import Network

enum MobileInputFailure: Error { case closed, busy }

@MainActor
final class MobileAccessServer {
  enum State: Equatable {
    case stopped, starting, waiting
    case ready(URL)
    case failed(String)
  }
  let serverID = UUID()
  private(set) var state: State = .stopped
  private(set) var authorization: MobileAuthorization
  var onChange: (() -> Void)?
  private let defaults: UserDefaults
  private let catalog: () -> [MobileTerminal]
  private let screen: (UUID) -> String?
  private let input: (MobileInput) throws -> Void
  private let assets: [String: (Data, String)]
  private let queue = DispatchQueue(label: "com.safethecode.chop.mobile", qos: .userInitiated)
  private var listener: NWListener?
  private var connections: [UUID: MobileConnection] = [:]
  private var address: MobileNetworkAddress?
  private var generation = UUID()
  private var timer: Task<Void, Never>?
  private var lastCatalog: [MobileTerminal] = []
  private var catalogData = Data()
  private var lastCatalogDate = Date.distantPast
  private var attempts: [String: (Date, Int)] = [:]
  private var inputRates: [UUID: (Date, Int)] = [:]
  private var requests: [UUID: [MobileInput]] = [:]
  private let catalogLimit = 196_608
  private let catalogLimitMessage = "터미널 정보가 너무 많아요. Mac에서 사용하지 않는 터미널을 닫은 뒤 새로고침해주세요."

  init(
    resources: URL, defaults: UserDefaults = .standard,
    catalog: @escaping () -> [MobileTerminal], screen: @escaping (UUID) -> String?,
    input: @escaping (MobileInput) throws -> Void
  ) throws {
    self.defaults = defaults
    self.catalog = catalog
    self.screen = screen
    self.input = input
    authorization = MobileAuthorization(savedDevices: defaults.data(forKey: "mobileDevices"))
    var assets: [String: (Data, String)] = [:]
    for (route, filename, type) in [
      ("/", "index.html", "text/html; charset=utf-8"),
      ("/mobile.css", "mobile.css", "text/css; charset=utf-8"),
      ("/mobile.js", "mobile.js", "text/javascript; charset=utf-8"),
    ] {
      assets[route] = (try Data(contentsOf: resources.appendingPathComponent(filename)), type)
    }
    self.assets = assets
  }

  func start(address: MobileNetworkAddress, port: UInt16 = 8787) throws {
    stop()
    self.address = address
    state = .starting
    onChange?()
    let generation = generation
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(
      host: .init(address.address), port: .init(rawValue: port)!)
    let listener: NWListener
    do { listener = try NWListener(using: parameters, on: .init(rawValue: port)!) } catch {
      fail()
      throw error
    }
    self.listener = listener
    listener.stateUpdateHandler = { [weak self, weak listener] state in
      Task { @MainActor in
        guard let self, self.generation == generation else { return }
        switch state {
        case .ready:
          guard let port = listener?.port,
            let url = URL(string: "http://\(address.address):\(port.rawValue)")
          else { return }
          self.state = .ready(url)
          self.defaults.set(Int(port.rawValue), forKey: "mobilePort")
          self.renewPairing()
          guard self.generation == generation, case .ready = self.state else { return }
          self.refreshCatalog()
          self.timer?.cancel()
          self.timer = Task { [weak self] in
            while !Task.isCancelled {
              self?.tick()
              do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
          }
        case .failed(let error):
          if case .posix(.EADDRINUSE) = error, port != 0 {
            do { try self.start(address: address, port: 0) } catch { self.fail() }
          } else {
            self.fail()
          }
        case .waiting: self.state = .waiting
        default: break
        }
        self.onChange?()
      }
    }
    listener.newConnectionHandler = { [weak self] connection in
      Task { @MainActor in
        guard let self, self.generation == generation else {
          connection.cancel()
          return
        }
        self.accept(connection)
      }
    }
    listener.start(queue: queue)
  }

  func stop() {
    generation = UUID()
    timer?.cancel()
    timer = nil
    listener?.cancel()
    listener = nil
    for connection in Array(connections.values) { connection.close() }
    connections.removeAll()
    state = .stopped
    onChange?()
  }

  func renewPairing() {
    do { try authorization.makePairing() } catch { fail() }
    onChange?()
  }

  func revokeAll() {
    authorization.revokeAll()
    saveDevices()
    for connection in Array(connections.values) where connection.deviceID != nil {
      if connection.isStream {
        connection.endStream("expired", message: "Mac에서 연결을 해제했어요.", discardUnsent: true)
      } else {
        connection.close()
      }
    }
    requests.removeAll()
    if case .ready = state { renewPairing() }
    onChange?()
  }

  var pairingURL: URL? {
    guard case .ready(let url) = state, let pairing = authorization.pairing else { return nil }
    return URL(string: url.absoluteString + "#pair=" + pairing.code)
  }

  private func fail() {
    stop()
    state = .failed("모바일 연결을 열지 못했어요. 다시 시도해주세요.")
    onChange?()
  }

  private func saveDevices() {
    defaults.set(authorization.savedDevices, forKey: "mobileDevices")
    onChange?()
  }

  private func accept(_ raw: NWConnection) {
    guard connections.count < 32, let address,
      case .hostPort(.ipv4(let peer), _) = raw.endpoint,
      address.contains(peer.debugDescription)
    else {
      raw.cancel()
      return
    }
    let connection = MobileConnection(raw, peer: peer.debugDescription)
    connections[connection.id] = connection
    connection.onRequest = { [weak self] connection, request in self?.handle(connection, request) }
    connection.onClose = { [weak self] id in self?.connections.removeValue(forKey: id) }
    connection.start(queue: queue)
  }

  private func handle(_ connection: MobileConnection, _ request: MobileHTTPRequest) {
    guard case .ready(let base) = state,
      request.headers["host"]?.lowercased() == base.absoluteString.dropFirst(7).lowercased(),
      request.headers["origin"].map({ $0 == base.absoluteString }) ?? true
    else {
      connection.reply(403, "이 주소로는 연결할 수 없어요.")
      return
    }
    if request.method == "GET", let asset = assets[request.path] {
      connection.respond(MobileHTTP.response(status: 200, type: asset.1, body: asset.0))
      return
    }
    if request.method == "POST", request.path == "/api/pair" {
      pair(connection, request)
      return
    }
    guard let header = request.headers["authorization"], header.lowercased().hasPrefix("bearer "),
      let device = authorization.authorize(String(header.dropFirst(7)))
    else {
      connection.reply(401, "Mac의 QR 코드로 다시 연결해주세요.")
      return
    }
    connection.deviceID = device.id
    if request.method == "POST", request.path == "/api/disconnect" {
      authorization.revoke(device.id)
      for stream in Array(connections.values) where stream.isStream && stream.deviceID == device.id
      {
        stream.endStream("expired", message: "Mac의 QR 코드로 다시 연결해주세요.", discardUnsent: true)
      }
      requests.removeValue(forKey: device.id)
      saveDevices()
      connection.json(["disconnected": true])
    } else if request.method == "GET", request.path == "/api/terminals" {
      refreshCatalog()
      if catalogData.count > catalogLimit {
        connection.reply(413, catalogLimitMessage)
      } else {
        connection.respond(MobileHTTP.response(status: 200, body: catalogData))
      }
    } else if request.method == "GET", request.path == "/api/events" {
      beginStream(connection, terminalID: nil)
    } else if request.method == "GET", request.path.hasPrefix("/api/terminals/"),
      request.path.hasSuffix("/events"),
      let id = UUID(uuidString: String(request.path.dropFirst(15).dropLast(7)))
    {
      refreshCatalog()
      guard lastCatalog.contains(where: { $0.id == id }) else {
        connection.reply(404, "터미널이 종료됐어요. 목록에서 다시 선택해주세요.")
        return
      }
      beginStream(connection, terminalID: id)
    } else if request.method == "POST", request.path == "/api/input" {
      receiveInput(connection, request, device: device.id)
    } else {
      connection.reply(404, "찾을 수 없는 주소예요.")
    }
  }

  private func pair(_ connection: MobileConnection, _ request: MobileHTTPRequest) {
    let now = Date()
    let previous = attempts[connection.peer] ?? (now, 0)
    let count = now.timeIntervalSince(previous.0) > 60 ? 0 : previous.1
    attempts = attempts.filter { now.timeIntervalSince($0.value.0) <= 60 }
    guard count < 10, attempts.count < 256 else {
      connection.reply(429, "연결 시도가 많아요. 잠시 뒤 다시 시도해주세요.")
      return
    }
    attempts[connection.peer] = (count == 0 ? now : previous.0, count + 1)
    struct Pair: Decodable {
      let code: String
      let name: String
    }
    guard let value = try? JSONDecoder().decode(Pair.self, from: request.body),
      value.name.utf8.count <= 128
    else {
      connection.reply(400, "연결 코드와 기기 이름을 확인해주세요.")
      return
    }
    do {
      let paired = try authorization.pair(code: value.code, name: value.name)
      saveDevices()
      connection.json(["token": paired.token])
      renewPairing()
    } catch MobileAuthorization.Failure.deviceLimit {
      connection.reply(409, "연결된 기기가 8개예요. Mac에서 연결을 해제한 뒤 다시 연결해주세요.")
    } catch { connection.reply(403, "연결 코드를 확인해주세요. Mac에서 새 QR 코드를 열 수 있어요.") }
  }

  private func receiveInput(
    _ connection: MobileConnection, _ request: MobileHTTPRequest, device: UUID
  ) {
    guard let value = try? JSONDecoder().decode(MobileInput.self, from: request.body), value.isValid
    else {
      connection.reply(400, "보낼 내용을 확인해주세요.")
      return
    }
    guard value.serverID == serverID else {
      connection.reply(409, "연결이 바뀌었어요. 터미널을 다시 열어주세요.")
      return
    }
    if let previous = requests[device]?.first(where: { $0.requestID == value.requestID }) {
      if previous == value {
        connection.json(["accepted": true])
      } else {
        connection.reply(409, "이미 사용한 전송 번호예요. 내용을 다시 확인해주세요.")
      }
      return
    }
    let now = Date()
    let rate = inputRates[device] ?? (now, 0)
    let count = now.timeIntervalSince(rate.0) > 1 ? 0 : rate.1
    guard count < 20 else {
      connection.reply(429, "입력이 많아요. 잠시 뒤 다시 보내주세요.")
      return
    }
    inputRates[device] = (count == 0 ? now : rate.0, count + 1)
    do {
      try input(value)
      var journal = requests[device, default: []]
      journal.append(value)
      requests[device] = Array(journal.suffix(256))
      connection.json(["accepted": true])
    } catch MobileInputFailure.busy {
      connection.reply(409, "Mac에서 입력 중이에요. 입력을 마친 뒤 다시 보내주세요.")
    } catch { connection.reply(404, "터미널이 종료됐어요. 목록에서 다시 선택해주세요.") }
  }

  private func refreshCatalog() {
    let current = catalog()
    lastCatalogDate = Date()
    guard catalogData.isEmpty || current != lastCatalog else { return }
    lastCatalog = current
    struct Catalog: Encodable {
      let serverID: UUID
      let terminals: [MobileTerminal]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    catalogData =
      (try? encoder.encode(Catalog(serverID: serverID, terminals: lastCatalog))) ?? Data()
  }

  private func beginStream(_ connection: MobileConnection, terminalID: UUID?) {
    refreshCatalog()
    guard catalogData.count <= catalogLimit else {
      connection.reply(413, catalogLimitMessage)
      return
    }
    let previous = connections.values.filter {
      $0.isStream && !$0.isEnding && $0.deviceID == connection.deviceID
    }
    if previous.count >= 2 { previous.first?.close() }
    connection.beginStream(terminalID: terminalID)
    connection.event("terminals", data: catalogData)
    connection.lastCatalog = catalogData
    tick()
  }

  private func tick() {
    let now = Date()
    if now.timeIntervalSince(lastCatalogDate) >= 1 {
      refreshCatalog()
      requests = requests.filter { authorization.isAuthorized($0.key, now: now) }
      inputRates = inputRates.filter { authorization.isAuthorized($0.key, now: now) }
    }
    if let pairing = authorization.pairing, pairing.expiresAt <= now { renewPairing() }
    var screens: [UUID: Data] = [:]
    for connection in Array(connections.values) where connection.isStream && !connection.isEnding {
      guard let device = connection.deviceID, authorization.isAuthorized(device, now: now) else {
        connection.endStream("expired", message: "Mac의 QR 코드로 다시 연결해주세요.", discardUnsent: true)
        continue
      }
      guard catalogData.count <= catalogLimit else {
        connection.endStream("unavailable", message: catalogLimitMessage, discardUnsent: true)
        continue
      }
      if connection.lastCatalog != catalogData {
        connection.event("terminals", data: catalogData)
        connection.lastCatalog = catalogData
      }
      if let id = connection.terminalID {
        guard lastCatalog.contains(where: { $0.id == id }) else {
          connection.endStream("closed", message: "터미널이 종료됐어요. 목록에서 다시 선택해주세요.")
          continue
        }
        if screens[id] == nil, let text = screen(id) {
          screens[id] = try? JSONSerialization.data(
            withJSONObject: [
              "id": id.uuidString, "text": text,
            ], options: .sortedKeys)
        }
        if let snapshot = screens[id], snapshot != connection.lastScreen {
          connection.event("output", data: snapshot)
          connection.lastScreen = snapshot
        }
      }
      if now.timeIntervalSince(connection.lastHeartbeat) > 15 {
        connection.write(Data(": keepalive\n\n".utf8))
        connection.lastHeartbeat = now
      }
    }
  }
}

@MainActor
private final class MobileConnection {
  let id = UUID()
  let peer: String
  var onRequest: ((MobileConnection, MobileHTTPRequest) -> Void)?
  var onClose: ((UUID) -> Void)?
  var deviceID: UUID?
  private(set) var terminalID: UUID?
  private(set) var isStream = false
  private(set) var isEnding = false
  var lastCatalog = Data()
  var lastScreen: Data?
  var lastHeartbeat = Date()
  private let raw: NWConnection
  private var buffer = Data()
  private var pending: [(Data, Bool)] = []
  private var pendingBytes = 0
  private var sending = false
  private var closed = false
  private var timeout: Task<Void, Never>?

  init(_ raw: NWConnection, peer: String) {
    self.raw = raw
    self.peer = peer
  }

  func start(queue: DispatchQueue) {
    raw.stateUpdateHandler = { [weak self] state in
      Task { @MainActor in
        if case .failed = state { self?.close() }
        if case .cancelled = state { self?.close() }
      }
    }
    raw.start(queue: queue)
    timeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      self?.close()
    }
    receive()
  }

  private func receive() {
    raw.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
      [weak self] data, _, complete, error in
      Task { @MainActor in
        guard let self, !self.closed else { return }
        guard !self.isStream else {
          self.close()
          return
        }
        if let data { self.buffer.append(data) }
        switch MobileHTTP.parse(self.buffer) {
        case .complete(let request):
          self.buffer.removeAll()
          self.onRequest?(self, request)
        case .invalid(let code): self.reply(code, "요청을 읽을 수 없어요.")
        case .incomplete:
          if complete || error != nil { self.close() } else { self.receive() }
        }
      }
    }
  }

  func respond(_ data: Data) { write(data, final: true) }
  func json(_ value: [String: Any]) {
    respond(
      MobileHTTP.response(
        status: 200, body: (try? JSONSerialization.data(withJSONObject: value)) ?? Data()))
  }
  func reply(_ status: Int, _ message: String) {
    let body = (try? JSONSerialization.data(withJSONObject: ["message": message])) ?? Data()
    respond(MobileHTTP.response(status: status, body: body))
  }

  func beginStream(terminalID: UUID?) {
    timeout?.cancel()
    isStream = true
    self.terminalID = terminalID
    write(
      Data(
        ("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nConnection: close\r\n"
          + MobileHTTP.securityHeaders + "\r\n").utf8))
    // A stream has no further client requests. Detect cancellation without retaining HTTP buffers.
    receive()
  }

  func event(_ name: String, value: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: value) else { return }
    event(name, data: data)
  }
  func event(_ name: String, data: Data) {
    write(Data("event: \(name)\ndata: ".utf8) + data + Data("\n\n".utf8))
  }
  func endStream(_ name: String, message: String, discardUnsent: Bool = false) {
    guard !isEnding else {
      if discardUnsent { close() }
      return
    }
    isEnding = true
    timeout?.cancel()
    timeout = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(10)) } catch { return }
      self?.close()
    }
    if discardUnsent {
      // Keep only the write already handed to Network.framework; discard queued private frames.
      pending = sending ? Array(pending.prefix(1)) : []
      pendingBytes = pending.reduce(0) { $0 + $1.0.count }
    }
    event(name, value: ["message": message])
    write(Data(), final: true)
  }

  func write(_ data: Data, final: Bool = false) {
    guard !closed else { return }
    guard pendingBytes + data.count <= 524_288 else {
      close()
      return
    }
    pending.append((data, final))
    pendingBytes += data.count
    flush()
  }

  private func flush() {
    guard !closed, !sending, let next = pending.first else { return }
    sending = true
    raw.send(
      content: next.0, isComplete: next.1,
      completion: .contentProcessed { [weak self] error in
        Task { @MainActor in
          guard let self, !self.closed else { return }
          self.pending.removeFirst()
          self.pendingBytes -= next.0.count
          self.sending = false
          if error != nil || next.1 { self.close() } else { self.flush() }
        }
      })
  }

  func close() {
    guard !closed else { return }
    closed = true
    timeout?.cancel()
    timeout = nil
    raw.cancel()
    pending.removeAll()
    pendingBytes = 0
    onClose?(id)
    onClose = nil
    onRequest = nil
  }
}
