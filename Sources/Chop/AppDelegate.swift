import AppKit
import ChopCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
  private var workspaceWindow: WorkspaceWindowController? { windowManager.active }
  private lazy var windowManager = WorkspaceWindowManager(engine: engine)
  private lazy var projectLibrary = ProjectLibraryController(
    manager: windowManager,
    store: ProjectLibraryStore(
      fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chop/projects.json")))
  private var projectPanel: NSOpenPanel?
  private var mobileAccess: MobileAccessController?
  private let engine = TerminalEngine()
  private lazy var activityNotifications = TerminalActivityNotifications()
  private let session = SessionCoordinator(
    store: SessionStore(
      fileURL:
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Chop/session.json")))

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(.regular)
    let mode = AppearanceMode.load()
    NSApp.appearance = mode.appearance
    do {
      try engine.start(appearanceMode: mode)
    } catch {
      let alert = NSAlert()
      alert.messageText = error.localizedDescription
      alert.addButton(withTitle: "종료")
      alert.runModal()
      NSApp.terminate(nil)
      return
    }
    configureMainMenu()
    engine.onAttention = { [weak self] terminal, status in
      guard let self else { return }
      for controller in windowManager.windows.values {
        guard
          let pane = controller.workspace.panes.values.first(where: { $0.terminal === terminal })
        else { continue }
        let paneID = pane.id
        activityNotifications.post(id: terminal.activityID, name: pane.name, status: status) {
          [weak self, weak controller, weak terminal] in
          guard let self, let controller, let terminal,
            controller.workspace.panes[paneID]?.terminal === terminal
          else { return }
          controller.workspace.activatePane(paneID)
          windowManager.activate(controller.id)
        }
        break
      }
    }
    engine.onActivityAcknowledged = { [weak self] id in self?.activityNotifications.clear(id) }
    projectLibrary.load()
    let saved = session.load()
    windowManager.onAppearanceChangeRequested = { [weak self] mode in self?.applyAppearance(mode) }
    if let saved, !saved.windows.isEmpty {
      for snapshot in saved.windows {
        windowManager.open(
          snapshot: snapshot, legacyDefaults: session.migratedLegacyWorkspace ? .standard : nil,
          recordVisit: false)
      }
      if let id = saved.focusedWindowID { windowManager.activate(id) }
    } else {
      windowManager.open()
    }
    session.attach(windowManager)
    session.saveNow()
    if let resources = Bundle.main.resourceURL {
      mobileAccess = try? MobileAccessController(
        manager: windowManager, resources: resources.appendingPathComponent("MobileWeb"))
      windowManager.onMobileConnectionRequested = { [weak self] in self?.openMobileConnection() }
      mobileAccess?.restoreIfEnabled()
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    if !flag {
      if let existing = windowManager.active {
        windowManager.activate(existing.id)
      } else {
        newWindow()
      }
    }
    return true
  }

  @objc private func newWindow() {
    windowManager.open(directory: workspaceWindow?.pane.workingDirectory)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func openProjectWindow() {
    guard projectPanel == nil else { return }
    let panel = NSOpenPanel()
    projectPanel = panel
    panel.title = "프로젝트 폴더에서 새 윈도우"
    panel.prompt = "열기"
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.directoryURL = workspaceWindow?.content.fileBrowser.rootURL
    let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
      self?.projectPanel = nil
      guard response == .OK, let self, let url = panel.url else { return }
      windowManager.open(directory: url.standardizedFileURL.path)
      NSApp.activate(ignoringOtherApps: true)
    }
    if let window = workspaceWindow?.window, window.attachedSheet == nil {
      panel.beginSheetModal(for: window, completionHandler: completion)
    } else {
      panel.begin(completionHandler: completion)
    }
  }

  @objc private func cloneProject() { windowManager.requestClone() }

  @objc private func openMobileConnection() {
    guard let mobileAccess else {
      let alert = NSAlert()
      alert.messageText = "모바일 연결 파일을 읽지 못했어요."
      alert.addButton(withTitle: "확인")
      alert.runModal()
      return
    }
    mobileAccess.showWindow(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
    let menu = NSMenu()
    for (title, action) in [
      ("새 윈도우", #selector(newWindow)),
      ("프로젝트 폴더에서 새 윈도우…", #selector(openProjectWindow)),
    ] {
      let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
      item.target = self
    }
    return menu
  }

  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if windowManager.needsConfirmClose || windowManager.isCloningProject {
      let alert = NSAlert()
      alert.messageText = "Chop을 종료할까요?"
      alert.informativeText =
        windowManager.isCloningProject
        ? "실행 중인 터미널 작업과 프로젝트 클론이 종료됩니다."
        : "실행 중인 터미널 작업이 종료됩니다."
      alert.addButton(withTitle: "취소")
      alert.addButton(withTitle: "종료")
      if alert.runModal() != .alertSecondButtonReturn { return .terminateCancel }
    }
    guard session.confirmTerminationIfUnsaved() else { return .terminateCancel }
    if windowManager.isCloningProject {
      windowManager.prepareToTerminate()
      Task {
        await windowManager.cancelClonesForTermination()
        sender.reply(toApplicationShouldTerminate: true)
      }
      return .terminateLater
    }
    return .terminateNow
  }

  func applicationWillTerminate(_ notification: Notification) {
    mobileAccess?.shutdown()
    session.prepareToTerminate()
    windowManager.shutdown()
    engine.shutdown()
  }

  @objc private func openTerminal() { workspaceWindow?.workspace.addTerminal() }
  @objc private func resumeCodex() { workspaceWindow?.workspace.requestCodexResume(.latest) }
  @objc private func chooseCodexSession() { workspaceWindow?.workspace.requestCodexResume(.choose) }
  @objc private func toggleActivityNotifications() {
    Task { [weak self] in await self?.activityNotifications.toggle() }
  }
  @objc private func findTerminalOutput() { workspaceWindow?.pane.showSearch() }
  @objc private func findNextOutput() { workspaceWindow?.pane.searchView?.selectMatch(by: 1) }
  @objc private func findPreviousOutput() { workspaceWindow?.pane.searchView?.selectMatch(by: -1) }
  @objc private func openWebPage() { workspaceWindow?.workspace.addWebPage() }
  @objc private func focusWebAddress() { workspaceWindow?.pane.browser?.focusAddress() }
  @objc private func reloadWebPage() { workspaceWindow?.pane.browser?.reload() }
  @objc private func webBack() { workspaceWindow?.pane.browser?.goBack() }
  @objc private func webForward() { workspaceWindow?.pane.browser?.goForward() }
  @objc private func webZoomIn() { workspaceWindow?.pane.browser?.changeZoom(by: 0.25) }
  @objc private func webZoomOut() { workspaceWindow?.pane.browser?.changeZoom(by: -0.25) }
  @objc private func webResetZoom() { workspaceWindow?.pane.browser?.resetZoom() }
  @objc private func increaseWorkspaceZoom() { windowManager.changeZoom(.increase) }
  @objc private func decreaseWorkspaceZoom() { windowManager.changeZoom(.decrease) }
  @objc private func resetWorkspaceZoom() { windowManager.changeZoom(.reset) }
  @objc private func openWebInBrowser() { workspaceWindow?.pane.browser?.openInBrowser() }
  @objc private func closeTerminal() { workspaceWindow?.workspace.requestCloseFocused() }
  @objc private func splitRight() { workspaceWindow?.workspace.splitRight() }
  @objc private func splitDown() { workspaceWindow?.workspace.splitDown() }
  @objc private func toggleLayoutEditing() { workspaceWindow?.workspace.toggleEditing() }
  @objc private func focusLeft() { workspaceWindow?.workspace.moveFocus(.left) }
  @objc private func focusRight() { workspaceWindow?.workspace.moveFocus(.right) }
  @objc private func focusUp() { workspaceWindow?.workspace.moveFocus(.up) }
  @objc private func focusDown() { workspaceWindow?.workspace.moveFocus(.down) }
  @objc private func swapLeft() { workspaceWindow?.workspace.swapFocusedPane(.left) }
  @objc private func swapRight() { workspaceWindow?.workspace.swapFocusedPane(.right) }
  @objc private func swapUp() { workspaceWindow?.workspace.swapFocusedPane(.up) }
  @objc private func swapDown() { workspaceWindow?.workspace.swapFocusedPane(.down) }
  @objc private func toggleZoom() { workspaceWindow?.workspace.toggleZoom() }
  @objc private func renamePane() { workspaceWindow?.workspace.requestRename() }
  @objc private func renameWindow() {
    guard let controller = workspaceWindow, controller.window === NSApp.keyWindow else { return }
    controller.requestRename()
  }
  @objc private func retrySave() { session.retrySave() }
  @objc private func toggleFileTree() { workspaceWindow?.content.toggleFileTree() }
  @objc private func chooseFileTreeFolder() {
    workspaceWindow?.content.showFileTree()
    guard workspaceWindow?.content.isFileTreeVisible == true else { return }
    workspaceWindow?.content.fileBrowser.chooseFolder()
  }

  @objc private func chooseAppearance(_ sender: NSMenuItem) {
    guard let value = sender.representedObject as? String,
      let mode = AppearanceMode(rawValue: value)
    else { return }
    applyAppearance(mode)
  }

  private func applyAppearance(_ mode: AppearanceMode) {
    engine.applyAppearance(mode)
    NSApp.appearance = mode.appearance
    windowManager.applyAppearance(mode)
    mode.save()
  }

  func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
    if menuItem.action == #selector(toggleActivityNotifications) {
      menuItem.state = activityNotifications.isEnabled ? .on : .off
      return !activityNotifications.isRequestingAuthorization
    }
    if menuItem.action == #selector(newWindow) { return true }
    if menuItem.action == #selector(openMobileConnection) { return true }
    if menuItem.action == #selector(openProjectWindow) { return projectPanel == nil }
    if menuItem.action == #selector(cloneProject) { return true }
    if menuItem.action == #selector(chooseAppearance(_:)) {
      menuItem.state =
        (menuItem.representedObject as? String) == engine.appearanceMode.rawValue ? .on : .off
      return true
    }
    guard let workspace = workspaceWindow?.workspace, workspaceWindow?.window?.isVisible == true
    else { return false }
    switch menuItem.action {
    case #selector(renameWindow):
      return workspaceWindow?.window === NSApp.keyWindow
        && workspaceWindow?.window?.attachedSheet == nil && NSApp.modalWindow == nil
    case #selector(increaseWorkspaceZoom): return windowManager.zoom.canIncrease
    case #selector(decreaseWorkspaceZoom): return windowManager.zoom.canDecrease
    case #selector(findTerminalOutput): return workspace.focusedPane.terminal != nil
    case #selector(findNextOutput), #selector(findPreviousOutput):
      return workspace.focusedPane.searchView?.matches.isEmpty == false
    case #selector(openTerminal): return workspace.canAddTerminal
    case #selector(resumeCodex), #selector(chooseCodexSession): return workspace.canResumeCodex
    case #selector(openWebPage): return workspace.canAddTerminal
    case #selector(focusWebAddress), #selector(reloadWebPage), #selector(webZoomIn),
      #selector(webZoomOut), #selector(webResetZoom), #selector(openWebInBrowser):
      return workspace.focusedPane.browser != nil
    case #selector(webBack): return workspace.focusedPane.browser?.canGoBack == true
    case #selector(webForward): return workspace.focusedPane.browser?.webView.canGoForward == true
    case #selector(toggleFileTree):
      menuItem.title =
        workspaceWindow?.content.isFileTreeVisible == true
        ? "파일 트리 숨기기" : "파일 트리 보기"
      return true
    case #selector(splitRight): return workspace.canSplit(workspace.focusedID, axis: .horizontal)
    case #selector(splitDown): return workspace.canSplit(workspace.focusedID, axis: .vertical)
    case #selector(toggleZoom): return workspace.focusedPane.canZoom
    case #selector(swapLeft): return workspace.canSwapFocusedPane(.left)
    case #selector(swapRight): return workspace.canSwapFocusedPane(.right)
    case #selector(swapUp): return workspace.canSwapFocusedPane(.up)
    case #selector(swapDown): return workspace.canSwapFocusedPane(.down)
    case #selector(closeTerminal):
      menuItem.title =
        workspace.isTabbed
        ? "탭 닫기"
        : workspace.focusedPane.browser != nil
          ? "웹사이트 닫기"
          : workspace.focusedPane.isRunning ? "터미널 닫기" : "빈 칸 제거"
      return workspace.focusedPane.isRunning || workspace.layout.paneIDs.count > 1
    default: return true
    }
  }

  private func configureMainMenu() {
    let mainMenu = NSMenu()

    let applicationItem = NSMenuItem()
    let applicationMenu = NSMenu(title: "Chop")
    applicationMenu.addItem(
      withTitle: "Chop에 관하여",
      action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
      keyEquivalent: ""
    )
    applicationMenu.addItem(.separator())
    applicationMenu.addItem(
      withTitle: "Chop 가리기",
      action: #selector(NSApplication.hide(_:)),
      keyEquivalent: "h"
    )
    applicationMenu.addItem(.separator())
    applicationMenu.addItem(
      withTitle: "Chop 종료",
      action: #selector(NSApplication.terminate(_:)),
      keyEquivalent: "q"
    )
    applicationItem.submenu = applicationMenu
    mainMenu.addItem(applicationItem)

    let fileItem = NSMenuItem()
    let fileMenu = NSMenu(title: "파일")
    let new = fileMenu.addItem(withTitle: "새 윈도우", action: #selector(newWindow), keyEquivalent: "n")
    new.target = self
    let project = fileMenu.addItem(
      withTitle: "프로젝트 폴더에서 새 윈도우…", action: #selector(openProjectWindow), keyEquivalent: "n")
    project.keyEquivalentModifierMask = [.command, .shift]
    project.target = self
    let clone = fileMenu.addItem(
      withTitle: "GitHub 프로젝트 클론…", action: #selector(cloneProject), keyEquivalent: "")
    clone.target = self
    fileMenu.addItem(
      withTitle: "모바일 연결…", action: #selector(openMobileConnection), keyEquivalent: ""
    ).target = self
    projectLibrary.install(in: fileMenu)
    fileItem.submenu = fileMenu
    mainMenu.addItem(fileItem)

    let terminalItem = NSMenuItem()
    let terminalMenu = NSMenu(title: "터미널")
    let open = terminalMenu.addItem(
      withTitle: "터미널 추가", action: #selector(openTerminal), keyEquivalent: "t")
    open.target = self
    let close = terminalMenu.addItem(
      withTitle: "터미널 닫기", action: #selector(closeTerminal), keyEquivalent: "w")
    close.target = self
    terminalMenu.addItem(.separator())
    terminalMenu.addItem(
      withTitle: "Codex 이어가기", action: #selector(resumeCodex), keyEquivalent: ""
    ).target = self
    terminalMenu.addItem(
      withTitle: "다른 Codex 세션 선택…", action: #selector(chooseCodexSession), keyEquivalent: ""
    ).target = self
    terminalMenu.addItem(.separator())
    for (title, action, key, modifiers) in [
      ("오른쪽으로 나누기", #selector(splitRight), "d", NSEvent.ModifierFlags.command),
      ("아래로 나누기", #selector(splitDown), "d", [.command, .shift]),
      ("레이아웃 편집", #selector(toggleLayoutEditing), "l", [.command, .shift]),
      ("칸 확대·복귀", #selector(toggleZoom), "\r", [.command, .shift]),
      ("칸 이름 바꾸기…", #selector(renamePane), "r", [.command, .shift]),
      ("레이아웃 다시 저장", #selector(retrySave), "", []),
      (
        "왼쪽 칸으로 이동", #selector(focusLeft), String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        [.command, .option]
      ),
      (
        "오른쪽 칸으로 이동", #selector(focusRight), String(UnicodeScalar(NSRightArrowFunctionKey)!),
        [.command, .option]
      ),
      (
        "위 칸으로 이동", #selector(focusUp), String(UnicodeScalar(NSUpArrowFunctionKey)!),
        [.command, .option]
      ),
      (
        "아래 칸으로 이동", #selector(focusDown), String(UnicodeScalar(NSDownArrowFunctionKey)!),
        [.command, .option]
      ),
      (
        "왼쪽 칸과 자리 바꾸기", #selector(swapLeft), String(UnicodeScalar(NSLeftArrowFunctionKey)!),
        [.command, .option, .shift]
      ),
      (
        "오른쪽 칸과 자리 바꾸기", #selector(swapRight), String(UnicodeScalar(NSRightArrowFunctionKey)!),
        [.command, .option, .shift]
      ),
      (
        "위 칸과 자리 바꾸기", #selector(swapUp), String(UnicodeScalar(NSUpArrowFunctionKey)!),
        [.command, .option, .shift]
      ),
      (
        "아래 칸과 자리 바꾸기", #selector(swapDown), String(UnicodeScalar(NSDownArrowFunctionKey)!),
        [.command, .option, .shift]
      ),
    ] {
      let item = terminalMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
      item.keyEquivalentModifierMask = modifiers
    }
    terminalItem.submenu = terminalMenu
    terminalMenu.addItem(.separator())
    terminalMenu.addItem(
      withTitle: "작업 완료·확인 요청 알림", action: #selector(toggleActivityNotifications),
      keyEquivalent: ""
    ).target = self
    mainMenu.addItem(terminalItem)

    let webItem = NSMenuItem()
    let webMenu = NSMenu(title: "웹사이트")
    for (title, action, key, modifiers) in [
      ("새 칸에서 웹사이트 열기", #selector(openWebPage), "b", NSEvent.ModifierFlags([.command, .shift])),
      ("주소 입력", #selector(focusWebAddress), "l", .command),
      ("새로고침", #selector(reloadWebPage), "r", .command),
      ("뒤로", #selector(webBack), "[", .command),
      ("앞으로", #selector(webForward), "]", .command),
      ("웹페이지 확대", #selector(webZoomIn), "=", [.command, .option]),
      ("웹페이지 축소", #selector(webZoomOut), "-", [.command, .option]),
      ("웹페이지 원래 크기", #selector(webResetZoom), "0", [.command, .option]),
      ("브라우저에서 열기", #selector(openWebInBrowser), "", .command),
    ] {
      let item = webMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
      item.keyEquivalentModifierMask = modifiers
    }
    webItem.submenu = webMenu
    mainMenu.addItem(webItem)

    let editItem = NSMenuItem()
    let editMenu = NSMenu(title: "편집")
    editMenu.addItem(withTitle: "복사", action: #selector(TerminalView.copy(_:)), keyEquivalent: "c")
    editMenu.addItem(
      withTitle: "붙여넣기", action: #selector(TerminalView.paste(_:)), keyEquivalent: "v")
    editMenu.addItem(
      withTitle: "전체 선택", action: #selector(TerminalView.selectAll(_:)), keyEquivalent: "a")
    editMenu.addItem(.separator())
    for (title, action, key, modifiers) in [
      ("터미널 출력 검색…", #selector(findTerminalOutput), "f", NSEvent.ModifierFlags.command),
      ("다음 검색 결과", #selector(findNextOutput), "g", .command),
      ("이전 검색 결과", #selector(findPreviousOutput), "g", [.command, .shift]),
    ] {
      let item = editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
      item.keyEquivalentModifierMask = modifiers
    }
    editMenu.addItem(.separator())
    for (title, action, key, modifiers) in [
      (
        "한 페이지 위로", #selector(TerminalView.scrollPageUp(_:)),
        String(UnicodeScalar(NSPageUpFunctionKey)!), NSEvent.ModifierFlags.shift
      ),
      (
        "한 페이지 아래로", #selector(TerminalView.scrollPageDown(_:)),
        String(UnicodeScalar(NSPageDownFunctionKey)!), .shift
      ),
      (
        "맨 위로 스크롤", #selector(TerminalView.scrollToTop(_:)),
        String(UnicodeScalar(NSUpArrowFunctionKey)!), .command
      ),
      (
        "맨 아래로 스크롤", #selector(TerminalView.scrollToBottom(_:)),
        String(UnicodeScalar(NSDownArrowFunctionKey)!), .command
      ),
    ] {
      let item = editMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.keyEquivalentModifierMask = modifiers
    }
    editItem.submenu = editMenu
    mainMenu.addItem(editItem)

    let viewItem = NSMenuItem()
    let viewMenu = NSMenu(title: "보기")
    for (title, action, key) in [
      ("화면 확대", #selector(increaseWorkspaceZoom), "+"),
      ("화면 축소", #selector(decreaseWorkspaceZoom), "-"),
      ("화면 원래 크기", #selector(resetWorkspaceZoom), "0"),
    ] {
      let item = viewMenu.addItem(withTitle: title, action: action, keyEquivalent: key)
      item.target = self
    }
    viewMenu.addItem(.separator())
    for mode in AppearanceMode.allCases {
      let item = viewMenu.addItem(
        withTitle: mode.title, action: #selector(chooseAppearance(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = mode.rawValue
    }
    viewMenu.addItem(.separator())
    let fileTree = viewMenu.addItem(
      withTitle: "파일 트리 보기", action: #selector(toggleFileTree), keyEquivalent: "e")
    fileTree.keyEquivalentModifierMask = [.command, .shift]
    fileTree.target = self
    let folder = viewMenu.addItem(
      withTitle: "폴더 선택…", action: #selector(chooseFileTreeFolder), keyEquivalent: "o")
    folder.target = self
    viewItem.submenu = viewMenu
    mainMenu.addItem(viewItem)

    let windowItem = NSMenuItem()
    let windowMenu = NSMenu(title: "윈도우")
    let rename = windowMenu.addItem(
      withTitle: "이름 바꾸기…", action: #selector(renameWindow), keyEquivalent: "r")
    rename.keyEquivalentModifierMask = [.command, .option]
    rename.target = self
    windowMenu.addItem(.separator())
    windowMenu.addItem(
      withTitle: "최소화",
      action: #selector(NSWindow.performMiniaturize(_:)),
      keyEquivalent: "m"
    )
    let closeWindow = windowMenu.addItem(
      withTitle: "닫기",
      action: #selector(NSWindow.performClose(_:)),
      keyEquivalent: "w"
    )
    closeWindow.keyEquivalentModifierMask = [.command, .shift]
    windowItem.submenu = windowMenu
    mainMenu.addItem(windowItem)

    NSApp.mainMenu = mainMenu
    NSApp.windowsMenu = windowMenu
  }
}
