import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  private var statusItem: NSStatusItem?
  private var deepLinkChannel: FlutterMethodChannel?
  private var pendingDeepLink: String?
  private var isQuitting = false

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    setupStatusItem()
    configureMainWindow()
    setupDeepLinkChannel()
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(
    _ sender: NSApplication,
    hasVisibleWindows flag: Bool
  ) -> Bool {
    if !flag {
      showMainWindow()
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
    return true
  }

  override func applicationShouldTerminate(
    _ sender: NSApplication
  ) -> NSApplication.TerminateReply {
    isQuitting = true
    return .terminateNow
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func application(_ application: NSApplication, open urls: [URL]) {
    var unhandled: [URL] = []
    var handledNodeDeck = false

    for url in urls {
      if url.scheme?.lowercased() == "nodedeck" {
        handledNodeDeck = true
        let rawURL = url.absoluteString
        DispatchQueue.main.async { [weak self] in
          guard let self = self else { return }
          if !self.deliverDeepLinkToFlutter(rawURL) {
            self.forwardDeepLink(rawURL, attempt: 0)
          }
        }
      } else {
        unhandled.append(url)
      }
    }

    if handledNodeDeck {
      DispatchQueue.main.async { [weak self] in
        self?.showMainWindow()
      }
    }

    if !unhandled.isEmpty {
      super.application(application, open: unhandled)
    }
  }

  // MARK: - NSWindowDelegate

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if isQuitting {
      return true
    }
    sender.orderOut(nil)
    return false
  }

  // MARK: - Menu Bar & Window Management

  private func configureMainWindow() {
    guard let window = mainFlutterWindow ?? NSApp.windows.first else {
      return
    }
    window.isReleasedWhenClosed = false
    if window.delegate == nil {
      window.delegate = self
    }
  }

  private func setupStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let button = item.button {
      if let symbolImage = NSImage(
        systemSymbolName: "terminal.fill",
        accessibilityDescription: "NodeDeck"
      ) {
        symbolImage.isTemplate = true
        button.image = symbolImage
      } else {
        button.title = "ND"
      }
      button.toolTip = "NodeDeck"
    }

    let isChinese = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
    let menu = NSMenu()

    let showItem = NSMenuItem(
      title: isChinese ? "打开 NodeDeck" : "Show NodeDeck",
      action: #selector(showMainWindow),
      keyEquivalent: ""
    )
    showItem.target = self
    menu.addItem(showItem)

    menu.addItem(.separator())

    let quitItem = NSMenuItem(
      title: isChinese ? "退出 NodeDeck" : "Quit NodeDeck",
      action: #selector(quitApp),
      keyEquivalent: ""
    )
    quitItem.target = self
    menu.addItem(quitItem)

    item.menu = menu
    statusItem = item
  }

  @objc private func showMainWindow() {
    configureMainWindow()
    NSApp.activate(ignoringOtherApps: true)
    if let window = mainFlutterWindow ?? NSApp.windows.first {
      if window.isMiniaturized {
        window.deminiaturize(nil)
      }
      window.makeKeyAndOrderFront(nil)
      window.orderFrontRegardless()
    }
  }

  @objc private func quitApp() {
    isQuitting = true
    NSApp.terminate(nil)
  }

  // MARK: - Deep-Link Forwarding

  private func setupDeepLinkChannel() {
    if deepLinkChannel != nil {
      return
    }
    let controller =
      (mainFlutterWindow?.contentViewController as? FlutterViewController)
      ?? NSApp.windows.compactMap { $0.contentViewController as? FlutterViewController }.first
    guard let flutterController = controller else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "com.nodedeck.app/deeplink",
      binaryMessenger: flutterController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      if call.method == "getInitialDeepLink" {
        let initial = self?.pendingDeepLink
        self?.pendingDeepLink = nil
        result(initial)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    deepLinkChannel = channel
  }

  @discardableResult
  private func deliverDeepLinkToFlutter(_ rawURL: String) -> Bool {
    setupDeepLinkChannel()
    pendingDeepLink = rawURL
    guard let channel = deepLinkChannel else {
      return false
    }
    channel.invokeMethod("onDeepLink", arguments: rawURL) { [weak self] response in
      if response as? Bool == true {
        self?.pendingDeepLink = nil
      }
    }
    return true
  }

  private func resolveStateDir() -> URL {
    if let envDir = ProcessInfo.processInfo.environment["NODEDECK_STATE_DIR"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !envDir.isEmpty
    {
      return URL(fileURLWithPath: envDir, isDirectory: true)
    }
    return FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/NodeDeck", isDirectory: true)
  }

  private func forwardDeepLink(_ rawURL: String, attempt: Int) {
    let maxAttempts = 20
    let stateDir = resolveStateDir()
    let portFile = stateDir.appendingPathComponent("ui-port.txt")
    let tokenFile = stateDir.appendingPathComponent("ui-token.txt")

    guard
      let portRaw = try? String(contentsOf: portFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
      let port = Int(portRaw),
      (1...65535).contains(port),
      let token = try? String(contentsOf: tokenFile, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines),
      !token.isEmpty,
      let endpoint = URL(string: "http://127.0.0.1:\(port)/api/deeplink"),
      let body = try? JSONSerialization.data(withJSONObject: ["url": rawURL])
    else {
      if attempt < maxAttempts {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
          [weak self] in
          self?.forwardDeepLink(rawURL, attempt: attempt + 1)
        }
      }
      return
    }

    var request = URLRequest(url: endpoint)
    request.httpMethod = "POST"
    request.timeoutInterval = 3.0
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(token, forHTTPHeaderField: "X-NodeDeck-UI-Token")
    request.httpBody = body

    URLSession.shared.dataTask(with: request) { [weak self] _, response, error in
      if let http = response as? HTTPURLResponse {
        if (200...299).contains(http.statusCode) || http.statusCode == 400 || http.statusCode == 404 {
          return
        }
      }
      if error != nil || (response as? HTTPURLResponse)?.statusCode == 401
        || ((response as? HTTPURLResponse)?.statusCode ?? 0) >= 500
      {
        if attempt < maxAttempts {
          DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) {
            self?.forwardDeepLink(rawURL, attempt: attempt + 1)
          }
        }
      }
    }.resume()
  }
}
