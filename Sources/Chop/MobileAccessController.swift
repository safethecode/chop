import AppKit
import ChopCore
import CoreImage.CIFilterBuiltins

@MainActor
final class MobileAccessController: NSWindowController {
  let server: MobileAccessServer
  private let defaults: UserDefaults
  private let addresses: () -> [MobileNetworkAddress]
  private var available: [MobileNetworkAddress] = []
  private let addressPicker = NSPopUpButton()
  private let startButton = NSButton(title: "연결 시작", target: nil, action: nil)
  private let automatic = NSButton(checkboxWithTitle: "Chop 실행 시 함께 시작", target: nil, action: nil)
  private let status = NSTextField(wrappingLabelWithString: "")
  private let qr = NSImageView()
  private let addressField = NSTextField(labelWithString: "")
  private let devices = NSTextField(labelWithString: "")
  private let copyButton = NSButton(title: "연결 링크 복사", target: nil, action: nil)
  private let renewButton = NSButton(title: "QR 새로 만들기", target: nil, action: nil)
  private let revokeButton = NSButton(title: "연결 모두 해제", target: nil, action: nil)
  private var qrBox = NSView()
  private var linkActions = NSStackView()

  init(
    manager: WorkspaceWindowManager, resources: URL, defaults: UserDefaults = .standard,
    addresses: @escaping () -> [MobileNetworkAddress] = MobileNetworkAddress.localAddresses
  ) throws {
    self.defaults = defaults
    self.addresses = addresses
    server = try MobileAccessServer(
      resources: resources, defaults: defaults,
      catalog: { [weak manager] in manager?.mobileTerminals() ?? [] },
      screen: { [weak manager] id in manager?.mobileTerminal(id)?.mobileOutput() },
      input: { [weak manager] value in
        guard let terminal = manager?.mobileTerminal(value.terminalID) else {
          throw MobileInputFailure.closed
        }
        try terminal.receiveMobileInput(value)
      })
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 310),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "모바일 연결"
    window.isReleasedWhenClosed = false
    super.init(window: window)
    configure()
    server.onChange = { [weak self] in self?.update() }
    refreshAddresses()
    update()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("Use init(manager:resources:).") }

  func restoreIfEnabled() {
    if defaults.bool(forKey: "mobileEnabled") && defaults.bool(forKey: "mobileAutomatic") {
      start()
    }
  }

  override func showWindow(_ sender: Any?) {
    switch server.state {
    case .ready, .starting, .waiting: break
    default: refreshAddresses()
    }
    update()
    if window?.isVisible != true { window?.center() }
    super.showWindow(sender)
    window?.makeKeyAndOrderFront(sender)
  }

  func shutdown() {
    server.stop()
    close()
  }

  private func configure() {
    guard let content = window?.contentView else { return }
    let title = NSTextField(labelWithString: "모바일 연결")
    title.font = .systemFont(ofSize: 20, weight: .semibold)
    let description = NSTextField(
      wrappingLabelWithString: "휴대폰에서 터미널을 보고 입력할 수 있어요. 암호화되지 않는 로컬 연결이므로 신뢰하는 네트워크에서 사용해주세요.")
    description.textColor = .secondaryLabelColor
    description.preferredMaxLayoutWidth = 432
    let label = NSTextField(labelWithString: "연결 주소")
    addressPicker.setAccessibilityLabel("모바일 연결 주소")
    let addressRow = NSStackView(views: [label, addressPicker])
    addressRow.spacing = 12
    addressPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)
    startButton.target = self
    startButton.action = #selector(toggle)
    automatic.state =
      defaults.object(forKey: "mobileAutomatic") == nil || defaults.bool(forKey: "mobileAutomatic")
      ? .on : .off
    automatic.target = self
    automatic.action = #selector(changeAutomatic)
    let startRow = NSStackView(views: [startButton, automatic])
    startRow.spacing = 16
    qr.imageScaling = .scaleProportionallyUpOrDown
    qr.setAccessibilityLabel("휴대폰 연결 QR 코드")
    qr.translatesAutoresizingMaskIntoConstraints = false
    qrBox.addSubview(qr)
    NSLayoutConstraint.activate([
      qr.centerXAnchor.constraint(equalTo: qrBox.centerXAnchor),
      qr.centerYAnchor.constraint(equalTo: qrBox.centerYAnchor),
      qr.widthAnchor.constraint(equalToConstant: 192),
      qr.heightAnchor.constraint(equalToConstant: 192),
      qrBox.heightAnchor.constraint(equalToConstant: 208),
    ])
    qrBox.wantsLayer = true
    qrBox.layer?.backgroundColor = NSColor.white.cgColor
    addressField.isSelectable = true
    addressField.setAccessibilityLabel("휴대폰 접속 주소")
    copyButton.target = self
    copyButton.action = #selector(copyLink)
    renewButton.target = self
    renewButton.action = #selector(renew)
    linkActions = NSStackView(views: [copyButton, renewButton])
    linkActions.spacing = 12
    revokeButton.target = self
    revokeButton.action = #selector(revoke)
    let deviceRow = NSStackView(views: [devices, revokeButton])
    deviceRow.spacing = 12
    devices.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let stack = NSStackView(views: [
      title, description, addressRow, startRow, status, qrBox, addressField, linkActions, deviceRow,
    ])
    stack.orientation = .vertical
    stack.alignment = .leading
    stack.spacing = 12
    stack.detachesHiddenViews = true
    stack.translatesAutoresizingMaskIntoConstraints = false
    content.addSubview(stack)
    NSLayoutConstraint.activate([
      stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
      stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
      stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
      stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -24),
    ])
    for view in [
      description, addressRow, startRow, status, qrBox, addressField, linkActions, deviceRow,
    ] {
      view.translatesAutoresizingMaskIntoConstraints = false
      view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }
    for view in [description, label, status, addressField, devices] {
      view.font = .systemFont(ofSize: 14, weight: .medium)
    }
  }

  private func refreshAddresses() {
    available = addresses()
    let selected = defaults.string(forKey: "mobileAddress")
    addressPicker.removeAllItems()
    addressPicker.addItems(withTitles: available.map(\.address))
    if let index = available.firstIndex(where: { $0.address == selected }) {
      addressPicker.selectItem(at: index)
    }
  }

  private func update() {
    let ready: Bool
    switch server.state {
    case .ready(let url):
      ready = true
      status.stringValue = "QR 코드를 스캔해 연결해주세요."
      addressField.stringValue = url.absoluteString
      qr.image = server.pairingURL.flatMap(Self.qrImage)
    case .starting:
      ready = false
      status.stringValue = "연결을 준비하고 있어요."
    case .waiting:
      ready = false
      status.stringValue = "네트워크 연결을 기다리고 있어요."
    case .failed(let message):
      ready = false
      status.stringValue = message
    case .stopped:
      ready = false
      status.stringValue = available.isEmpty ? "연결 주소를 찾지 못했어요. 네트워크 연결을 확인해주세요." : ""
    }
    let running = ready || server.state == .starting || server.state == .waiting
    startButton.title = running ? "연결 중지" : "연결 시작"
    startButton.isEnabled = running || !available.isEmpty
    addressPicker.isEnabled = !running
    qrBox.isHidden = !ready
    addressField.isHidden = !ready
    linkActions.isHidden = !ready
    status.isHidden = status.stringValue.isEmpty
    let allowed = server.authorization.devices.filter { $0.expiresAt > Date() }
    devices.stringValue = "연결한 기기 \(allowed.count)개"
    devices.toolTip = allowed.map(\.name).joined(separator: "\n")
    revokeButton.isEnabled = !allowed.isEmpty
    window?.setContentSize(NSSize(width: 480, height: ready ? 660 : 310))
  }

  @objc private func toggle() {
    switch server.state {
    case .ready, .starting, .waiting:
      defaults.set(false, forKey: "mobileEnabled")
      server.stop()
    default: start()
    }
  }

  private func start() {
    guard available.indices.contains(addressPicker.indexOfSelectedItem) else {
      update()
      return
    }
    let address = available[addressPicker.indexOfSelectedItem]
    defaults.set(address.address, forKey: "mobileAddress")
    defaults.set(automatic.state == .on, forKey: "mobileAutomatic")
    defaults.set(true, forKey: "mobileEnabled")
    let saved = defaults.integer(forKey: "mobilePort")
    let port = UInt16(exactly: saved).flatMap { $0 > 0 ? $0 : nil } ?? 8787
    do { try server.start(address: address, port: port) } catch {
      status.stringValue = "모바일 연결을 열지 못했어요. 다시 시도해주세요."
      status.isHidden = false
    }
  }

  @objc private func changeAutomatic() {
    defaults.set(automatic.state == .on, forKey: "mobileAutomatic")
  }
  @objc private func renew() { server.renewPairing() }
  @objc private func copyLink() {
    guard let url = server.pairingURL, let clipboard = SystemPasteboard.general() else { return }
    clipboard.clearContents()
    clipboard.setString(url.absoluteString, forType: .string)
  }
  @objc private func revoke() {
    let alert = NSAlert()
    alert.messageText = "연결한 기기를 모두 해제할까요?"
    alert.informativeText = "다시 연결하려면 새 QR 코드를 스캔해야 해요."
    alert.addButton(withTitle: "모두 해제")
    alert.addButton(withTitle: "취소")
    if alert.runModal() == .alertFirstButtonReturn { server.revokeAll() }
  }

  static func qrImage(_ url: URL) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(url.absoluteString.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    else { return nil }
    let extent = output.extent.insetBy(dx: -32, dy: -32)
    let background = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: extent)
    guard let image = CIContext().createCGImage(output.composited(over: background), from: extent)
    else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: 192, height: 192))
  }
}
