import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate, NSWindowDelegate {
  private var menuBarController: MenuBarPopoverController?
  private var deepLinkChannel: FlutterMethodChannel?
  private var pendingDeepLink: String?
  private var isQuitting = false

  override func applicationDidFinishLaunching(_ notification: Notification) {
    // Note: FlutterAppDelegate does NOT implement applicationDidFinishLaunching:,
    // so calling super.applicationDidFinishLaunching(notification) throws an
    // unrecognized-selector NSException inside AppKit and silently aborts setup.
    setupStatusItem()
    configureMainWindow()
    setupDeepLinkChannel()
    if shouldStartSilently() {
      DispatchQueue.main.async { [weak self] in
        self?.mainFlutterWindow?.orderOut(nil)
      }
    }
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
    MainActor.assumeIsolated {
      menuBarController?.shutdown()
      menuBarController = nil
    }
    return super.applicationShouldTerminate(sender)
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

  private func shouldStartSilently() -> Bool {
    let args = ProcessInfo.processInfo.arguments
    if args.contains("--silent") || args.contains("--background") {
      return true
    }
    let settingsPath = resolveStateDir().appendingPathComponent("settings.json")
    guard
      let data = try? Data(contentsOf: settingsPath),
      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    else {
      return false
    }
    return (obj["silent_start"] as? Bool) == true
  }

  private func setupStatusItem() {
    MainActor.assumeIsolated {
      let controller = MenuBarPopoverController(
        onOpenDashboard: { [weak self] in
          self?.showMainWindow()
        },
        onQuit: { [weak self] in
          self?.quitApp()
        }
      )
      self.menuBarController = controller
    }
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
    Task { @MainActor [weak self] in
      self?.menuBarController?.shutdown()
      self?.menuBarController = nil
      NSApp.terminate(nil)
    }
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
