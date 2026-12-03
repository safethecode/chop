import AppKit
import ChopCore
import GhosttyKit

private func wakeupGhostty(_ userdata: UnsafeMutableRawPointer?) {
  TerminalEngine.wakeup()
}

enum TerminalError: LocalizedError {
  case initialization, configuration, surface

  var errorDescription: String? {
    switch self {
    case .initialization: "터미널을 준비하지 못했어요."
    case .configuration: "터미널 설정을 읽지 못했어요."
    case .surface: "터미널을 열지 못했어요."
    }
  }
}

@MainActor
final class TerminalEngine: NSObject {
  private static weak var shared: TerminalEngine?
  private(set) var app: ghostty_app_t?
  private var configs: [AppearanceMode: ghostty_config_t] = [:]
  private let terminals = NSHashTable<TerminalView>.weakObjects()
  private(set) var appearanceMode: AppearanceMode = .light
  private let clipboard: () -> NSPasteboard?
  let command: String?
  private var serverMonitor: Task<Void, Never>?
  var onAttention: ((TerminalView, ProgramStatus) -> Void)?
  var onActivityAcknowledged: ((UUID) -> Void)?

  init(
    clipboard: @escaping () -> NSPasteboard? = { SystemPasteboard.general() },
    command: String? = nil
  ) {
    self.clipboard = clipboard
    self.command = command
    super.init()
  }

  func start(resources: URL? = Bundle.main.resourceURL, appearanceMode: AppearanceMode = .light)
    throws
  {
    guard app == nil else { return }
    guard let resources else { throw TerminalError.configuration }
    setenv("GHOSTTY_RESOURCES_DIR", resources.appendingPathComponent("ghostty").path, 1)
    guard ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) == GHOSTTY_SUCCESS else {
      throw TerminalError.initialization
    }
    do {
      // Validate both bundled modes before starting any shell. Switching later
      // only updates existing surfaces; it never creates a replacement PTY.
      for mode in AppearanceMode.allCases {
        guard let config = ghostty_config_new() else { throw TerminalError.configuration }
        configs[mode] = config
        for filename in ["terminal.conf", "terminal-\(mode.rawValue).conf"] {
          let path = resources.appendingPathComponent(filename).path
          guard path.withCString({ chop_ghostty_config_load_file(config, $0) }) else {
            throw TerminalError.configuration
          }
        }
        ghostty_config_finalize(config)
        for pattern in TerminalFileLink.patterns {
          guard pattern.withCString({ chop_ghostty_config_add_file_link(config, $0) }) else {
            throw TerminalError.configuration
          }
        }
        guard ghostty_config_diagnostics_count(config) == 0 else {
          throw TerminalError.configuration
        }
      }
    } catch {
      shutdown()
      throw error
    }
    self.appearanceMode = appearanceMode

    Self.shared = self
    // The embedder calls actions and clipboard callbacks on the app thread.
    // Only wakeup may run on an IO thread; it queues a tick without retaining
    // any raw userdata pointer across the dispatch boundary.
    var runtime = ghostty_runtime_config_s(
      userdata: nil,
      supports_selection_clipboard: false,
      wakeup_cb: wakeupGhostty,
      action_cb: { _, target, action in
        MainActor.assumeIsolated { TerminalEngine.handle(target: target, action: action) }
      },
      read_clipboard_cb: { userdata, _, state in
        MainActor.assumeIsolated {
          guard let view = TerminalEngine.view(userdata), let surface = view.surface else { return }
          let mobile = view.takeMobilePaste()
          let text = mobile ?? TerminalEngine.shared?.readClipboardText() ?? ""
          text.withCString {
            ghostty_surface_complete_clipboard_request(surface, $0, state, mobile != nil)
          }
        }
      },
      confirm_read_clipboard_cb: { userdata, text, state, request in
        MainActor.assumeIsolated {
          TerminalEngine.confirmPaste(
            userdata: userdata, text: text, state: state, request: request)
        }
      },
      write_clipboard_cb: { _, text, _, confirm in
        MainActor.assumeIsolated {
          guard !confirm, let text else { return }
          TerminalEngine.shared?.writeClipboardText(String(cString: text))
        }
      },
      close_surface_cb: { userdata, _ in
        MainActor.assumeIsolated {
          guard let view = TerminalEngine.view(userdata) else { return }
          DispatchQueue.main.async { [weak view] in view?.onExit?() }
        }
      }
    )
    guard let app = ghostty_app_new(&runtime, configs[appearanceMode]) else {
      shutdown()
      throw TerminalError.initialization
    }
    self.app = app
    ghostty_app_set_color_scheme(app, appearanceMode.ghosttyScheme)
    let center = NotificationCenter.default
    center.addObserver(
      self, selector: #selector(focusChanged), name: NSApplication.didBecomeActiveNotification,
      object: nil)
    center.addObserver(
      self, selector: #selector(focusChanged), name: NSApplication.didResignActiveNotification,
      object: nil)
    center.addObserver(
      self, selector: #selector(focusChanged), name: NSWindow.didBecomeKeyNotification,
      object: nil)
    center.addObserver(
      self, selector: #selector(keyboardChanged),
      name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
    focusChanged()
    monitorLocalServers()
  }

  func shutdown() {
    serverMonitor?.cancel()
    serverMonitor = nil
    NotificationCenter.default.removeObserver(self)
    if let app { ghostty_app_free(app) }
    app = nil
    for config in configs.values { ghostty_config_free(config) }
    configs.removeAll()
    terminals.removeAllObjects()
    Self.shared = nil
  }

  func readClipboardText() -> String { clipboard()?.string(forType: .string) ?? "" }

  @discardableResult
  func writeClipboardText(_ text: String) -> Bool {
    guard let clipboard = clipboard() else { return false }
    clipboard.clearContents()
    return clipboard.setString(text, forType: .string)
  }

  private func monitorLocalServers() {
    serverMonitor = Task { [weak self] in
      while !Task.isCancelled {
        guard let self, app != nil else { return }
        let targets = terminals.allObjects.map { ($0, $0.serverDiscoveryTarget()) }
          .filter { $0.1.rootPID > 0 }
        let roots = targets.map(\.1)
        let scan = Task.detached(priority: .utility) { LocalServerDiscovery.scan(targets: roots) }
        let result = await withTaskCancellationHandler {
          await scan.value
        } onCancel: {
          scan.cancel()
        }
        guard !Task.isCancelled, app != nil else { return }
        for (terminal, target) in targets
        where terminal.childPID == target.rootPID
          && terminal.workingDirectory == target.workingDirectory
        {
          terminal.updateLocalServers(result[target.rootPID] ?? [])
        }
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
      }
    }
  }

  func applyAppearance(_ mode: AppearanceMode) {
    guard let app, let config = configs[mode], mode != appearanceMode else { return }
    appearanceMode = mode
    ghostty_app_set_color_scheme(app, mode.ghosttyScheme)
    // The pinned embedder clones this config and propagates it to every
    // surface, including panes detached from the view tree while zoomed.
    ghostty_app_update_config(app, config)
    for terminal in terminals.allObjects { terminal.applyAppearance(mode) }
  }

  func register(_ terminal: TerminalView) {
    terminals.add(terminal)
    terminal.onAttention = { [weak self, weak terminal] status in
      guard let terminal else { return }
      self?.onAttention?(terminal, status)
    }
    terminal.onActivityAcknowledged = { [weak self, weak terminal] in
      guard let terminal else { return }
      self?.onActivityAcknowledged?(terminal.activityID)
    }
    terminal.applyAppearance(appearanceMode)
  }

  private func tick() {
    if let app { ghostty_app_tick(app) }
  }

  nonisolated fileprivate static func wakeup() {
    DispatchQueue.main.async { TerminalEngine.shared?.tick() }
  }

  @objc private func focusChanged() {
    if let app { ghostty_app_set_focus(app, NSApp.isActive) }
    for terminal in terminals.allObjects { terminal.refreshActivityFocus() }
  }

  @objc private func keyboardChanged() {
    if let app { ghostty_app_keyboard_changed(app) }
  }

  private static func view(_ userdata: UnsafeMutableRawPointer?) -> TerminalView? {
    guard let userdata else { return nil }
    return Unmanaged<TerminalView>.fromOpaque(userdata).takeUnretainedValue()
  }

  private static func handle(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
    guard target.tag == GHOSTTY_TARGET_SURFACE,
      let surface = target.target.surface,
      let view = view(ghostty_surface_userdata(surface))
    else { return false }
    switch action.tag {
    case CHOP_ACTION_PROGRAM_STATUS:
      let value = action.action.chop_program_status
      switch value.event {
      case CHOP_PROGRAM_STATUS_REPORT:
        guard value.len <= 4087, let data = value.data else { return false }
        let bytes = UnsafeBufferPointer(start: data, count: Int(value.len))
        let body = String(decoding: bytes.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        view.receiveProgramStatus(body)
      case CHOP_PROGRAM_STATUS_PROMPT: view.beginActivityPrompt()
      case CHOP_PROGRAM_STATUS_RESET: view.resetActivity()
      default: return false
      }
    case GHOSTTY_ACTION_PROGRESS_REPORT:
      let value = action.action.progress_report
      view.receiveProgress(state: value.state, progress: value.progress)
    case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
      // Ghostty classifies very short macOS sessions as abnormal regardless
      // of exit status. Chop always returns an exited shell to an empty slot.
      DispatchQueue.main.async { [weak view] in view?.onExit?() }
    case GHOSTTY_ACTION_SET_TITLE:
      if let title = action.action.set_title.title { view.terminalTitle = String(cString: title) }
    case GHOSTTY_ACTION_PWD:
      if let path = action.action.pwd.pwd { view.workingDirectory = String(cString: path) }
    case GHOSTTY_ACTION_MOUSE_SHAPE:
      view.setMouseShape(action.action.mouse_shape)
    case GHOSTTY_ACTION_MOUSE_OVER_LINK:
      let value = action.action.mouse_over_link
      view.setHoveredLink(linkText(value.url, count: value.len))
    case GHOSTTY_ACTION_OPEN_URL:
      let value = action.action.open_url
      if let text = linkText(value.url, count: value.len) {
        // The callback runs with the terminal lock held. Copy the text and open after it returns.
        let directory = view.workingDirectory
        DispatchQueue.main.async { [weak view] in view?.openLink(text, workingDirectory: directory)
        }
      }
    case GHOSTTY_ACTION_RENDER:
      ghostty_surface_draw(surface)
    default:
      return false
    }
    return true
  }

  private static func linkText<T: BinaryInteger>(_ pointer: UnsafePointer<CChar>?, count: T)
    -> String?
  {
    guard let pointer, count > 0, count <= 16_384 else { return nil }
    let bytes = UnsafeRawBufferPointer(start: pointer, count: Int(count))
    return String(bytes: bytes, encoding: .utf8)
  }

  private static func confirmPaste(
    userdata: UnsafeMutableRawPointer?, text: UnsafePointer<CChar>?,
    state: UnsafeMutableRawPointer?, request: ghostty_clipboard_request_e
  ) {
    guard let view = view(userdata), let surface = view.surface else { return }
    // OSC clipboard reads are denied in terminal.conf. Only explicit paste
    // confirmation requests can expose clipboard contents.
    guard request == GHOSTTY_CLIPBOARD_REQUEST_PASTE, let text else {
      ghostty_surface_complete_clipboard_request(surface, "", state, true)
      return
    }
    let value = String(cString: text)
    let alert = NSAlert()
    alert.messageText = "여러 줄을 붙여넣을까요?"
    alert.informativeText = "줄바꿈이 있는 내용은 명령을 실행할 수 있어요."
    alert.addButton(withTitle: "붙여넣기")
    alert.addButton(withTitle: "취소")
    // Called on the main thread, before returning to Ghostty's read callback.
    let confirmed = alert.runModal() == .alertFirstButtonReturn
    let contents = confirmed ? value : ""
    contents.withCString {
      ghostty_surface_complete_clipboard_request(surface, $0, state, true)
    }
  }
}
