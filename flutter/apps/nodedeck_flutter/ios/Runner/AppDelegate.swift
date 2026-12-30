import Darwin
import Flutter
import Security
import UIKit
import UniformTypeIdentifiers

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private let engineQueue = DispatchQueue(label: "com.nodedeck.app.engine", qos: .userInitiated)
  private var engineChannel: FlutterMethodChannel?
  private var deepLinkChannel: FlutterMethodChannel?
  private var platformChannel: FlutterMethodChannel?
  private var pendingDeepLink: String?
  private var pendingPickDestDir: URL?
  private var pendingPickResult: FlutterResult?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if let url = launchOptions?[.url] as? URL, url.scheme?.lowercased() == "nodedeck" {
      pendingDeepLink = url.absoluteString
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func application(
    _ app: UIApplication,
    open url: URL,
    options: [UIApplication.OpenURLOptionsKey: Any] = [:]
  ) -> Bool {
    if url.scheme?.lowercased() == "nodedeck" {
      deliverDeepLink(url.absoluteString)
      return true
    }
    return super.application(app, open: url, options: options)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let streamRegistrar = engineBridge.pluginRegistry.registrar(forPlugin: "StreamTexturePlugin") {
      StreamTexturePlugin.register(with: streamRegistrar)
    }

    let messenger = engineBridge.applicationRegistrar.messenger()

    let channel = FlutterMethodChannel(
      name: "com.nodedeck.app/engine",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate released", details: nil))
        return
      }
      switch call.method {
      case "startEngine":
        self.engineQueue.async {
          let startResult = self.startEmbeddedEngine()
          DispatchQueue.main.async {
            switch startResult {
            case .success(let payload):
              result(payload)
            case .failure(let err):
              result(
                FlutterError(
                  code: "ENGINE_START_FAILED",
                  message: err.localizedDescription,
                  details: nil
                )
              )
            }
          }
        }
      case "stopEngine":
        self.engineQueue.async {
          nodedeck_mobile_engine_stop()
          DispatchQueue.main.async {
            result(true)
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.engineChannel = channel

    let dlChannel = FlutterMethodChannel(
      name: "com.nodedeck.app/deeplink",
      binaryMessenger: messenger
    )
    dlChannel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "getInitialDeepLink":
        let initial = self?.pendingDeepLink
        self?.pendingDeepLink = nil
        result(initial)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.deepLinkChannel = dlChannel

    if let queued = pendingDeepLink {
      deliverDeepLink(queued)
    }

    let platChannel = FlutterMethodChannel(
      name: "com.nodedeck.app/platform",
      binaryMessenger: messenger
    )
    platChannel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "openUrl":
        if let args = call.arguments as? [String: Any],
           let raw = args["url"] as? String,
           let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)) {
          DispatchQueue.main.async {
            UIApplication.shared.open(url, options: [:]) { ok in
              result(ok)
            }
          }
        } else {
          result(false)
        }
      case "installIpa", "shareFile":
        guard let args = call.arguments as? [String: Any],
              let rawPath = args["path"] as? String else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing file path", details: nil))
          return
        }
        self?.presentShareSheet(filePath: rawPath, result: result)
      case "pickFilesToDir":
        guard let args = call.arguments as? [String: Any],
              let rawDest = args["destDir"] as? String else {
          result(FlutterError(code: "INVALID_ARGS", message: "Missing destDir", details: nil))
          return
        }
        self?.presentDocumentPicker(destDir: rawDest, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.platformChannel = platChannel
  }

  private func presentShareSheet(filePath rawPath: String, result: @escaping FlutterResult) {
    let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed) else {
      result(FlutterError(code: "NOT_FOUND", message: "File not found", details: trimmed))
      return
    }
    DispatchQueue.main.async { [weak self] in
      guard let presenter = self?.topViewController() else {
        result(FlutterError(code: "NO_VIEW_CONTROLLER", message: "Unable to find active view controller", details: nil))
        return
      }
      if presenter is UIActivityViewController {
        result("already_presented")
        return
      }
      let fileURL = URL(fileURLWithPath: trimmed)
      let activityVC = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
      if let pop = activityVC.popoverPresentationController {
        pop.sourceView = presenter.view
        pop.sourceRect = CGRect(
          x: presenter.view.bounds.midX,
          y: presenter.view.bounds.midY,
          width: 1,
          height: 1
        )
        pop.permittedArrowDirections = []
      }
      var settled = false
      activityVC.completionWithItemsHandler = { _, completed, _, _ in
        if !settled {
          settled = true
          result(completed ? "shared" : "dismissed")
        }
      }
      presenter.present(activityVC, animated: true, completion: nil)
    }
  }

  private func presentDocumentPicker(destDir rawDest: String, result: @escaping FlutterResult) {
    let trimmed = rawDest.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      result(FlutterError(code: "INVALID_ARGS", message: "Empty destDir", details: nil))
      return
    }
    let destURL = URL(fileURLWithPath: trimmed, isDirectory: true)
    try? FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(FlutterError(code: "UNAVAILABLE", message: "AppDelegate released", details: nil))
        return
      }
      guard let presenter = self.topViewController() else {
        result(FlutterError(code: "NO_VIEW_CONTROLLER", message: "Unable to find active view controller", details: nil))
        return
      }
      if let previous = self.pendingPickResult {
        previous([])
        self.pendingPickResult = nil
        self.pendingPickDestDir = nil
      }
      self.pendingPickDestDir = destURL
      self.pendingPickResult = result
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
      picker.delegate = self
      picker.allowsMultipleSelection = true
      if let pop = picker.popoverPresentationController {
        pop.sourceView = presenter.view
        pop.sourceRect = CGRect(
          x: presenter.view.bounds.midX,
          y: presenter.view.bounds.midY,
          width: 1,
          height: 1
        )
        pop.permittedArrowDirections = []
      }
      presenter.present(picker, animated: true, completion: nil)
    }
  }

  private func uniqueDestinationURL(in dir: URL, preferredName: String) -> URL {
    let sanitized = preferredName.isEmpty ? "imported_file" : preferredName
    let fm = FileManager.default
    var candidate = dir.appendingPathComponent(sanitized)
    if !fm.fileExists(atPath: candidate.path) {
      return candidate
    }
    let baseURL = URL(fileURLWithPath: sanitized)
    let stem = baseURL.deletingPathExtension().lastPathComponent
    let ext = baseURL.pathExtension
    for idx in 1...999 {
      let name = ext.isEmpty ? "\(stem) (\(idx))" : "\(stem) (\(idx)).\(ext)"
      candidate = dir.appendingPathComponent(name)
      if !fm.fileExists(atPath: candidate.path) {
        return candidate
      }
    }
    let fallback = ext.isEmpty
      ? "\(stem)-\(Int(Date().timeIntervalSince1970))"
      : "\(stem)-\(Int(Date().timeIntervalSince1970)).\(ext)"
    return dir.appendingPathComponent(fallback)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    let result = pendingPickResult
    let destDir = pendingPickDestDir
    pendingPickResult = nil
    pendingPickDestDir = nil
    guard let result = result, let destDir = destDir else { return }

    var copied: [String] = []
    let fm = FileManager.default
    for srcURL in urls {
      let accessed = srcURL.startAccessingSecurityScopedResource()
      defer {
        if accessed {
          srcURL.stopAccessingSecurityScopedResource()
        }
      }
      let dstURL = uniqueDestinationURL(in: destDir, preferredName: srcURL.lastPathComponent)
      do {
        try fm.copyItem(at: srcURL, to: dstURL)
        copied.append(dstURL.path)
      } catch {
        continue
      }
    }
    result(copied)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingPickResult
    pendingPickResult = nil
    pendingPickDestDir = nil
    result?([])
  }

  func deliverDeepLink(_ rawURL: String) {
    let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    pendingDeepLink = trimmed
    DispatchQueue.main.async { [weak self] in
      guard let self = self, let channel = self.deepLinkChannel else { return }
      channel.invokeMethod("onDeepLink", arguments: trimmed) { [weak self] response in
        if response as? Bool == true {
          self?.pendingDeepLink = nil
        }
      }
    }
  }

  private func topViewController() -> UIViewController? {
    let windowScenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
    let orderedScenes = windowScenes.sorted { lhs, rhs in
      let lActive = lhs.activationState == .foregroundActive
      let rActive = rhs.activationState == .foregroundActive
      return lActive && !rActive
    }
    var rootVC: UIViewController?
    for scene in orderedScenes {
      if let keyRoot = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
        rootVC = keyRoot
        break
      }
      if let firstRoot = scene.windows.first?.rootViewController {
        rootVC = firstRoot
        break
      }
    }
    var current = rootVC
    while let presented = current?.presentedViewController {
      current = presented
    }
    return current
  }

  private func startEmbeddedEngine() -> Result<[String: Any], NSError> {
    let baseDir =
      FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    let stateDir = baseDir.appendingPathComponent("NodeDeck", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
    } catch {
      return .failure(error as NSError)
    }
    seedKeychainDeviceId(into: stateDir)

    let devName = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !devName.isEmpty {
      setenv("NODEDECK_DEVICE_NAME", devName, 1)
    }
    var configuredUpdateDir = false
    if let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
      try? FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
      setenv("NODEDECK_LOCAL_FILES_DIR", docsDir.path, 1)
      let updDir = docsDir.appendingPathComponent("Updates", isDirectory: true)
      if (try? FileManager.default.createDirectory(at: updDir, withIntermediateDirectories: true)) != nil {
        setenv("NODEDECK_UPDATE_DIR", updDir.path, 1)
        configuredUpdateDir = true
      }
    }
    if !configuredUpdateDir,
       let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
      let updDir = cachesDir.appendingPathComponent("nodedeck-updates", isDirectory: true)
      try? FileManager.default.createDirectory(at: updDir, withIntermediateDirectories: true)
      setenv("NODEDECK_UPDATE_DIR", updDir.path, 1)
    }
    if let lanIp = Self.detectPrimaryLanIPv4() {
      setenv("NODEDECK_LAN_IP", lanIp, 1)
    }

    var port: UInt16 = 0
    var tokenBuf = [CChar](repeating: 0, count: 256)
    let rc: Int32 = stateDir.path.withCString { cPath in
      tokenBuf.withUnsafeMutableBufferPointer { buf in
        nodedeck_mobile_engine_start(cPath, &port, buf.baseAddress, buf.count)
      }
    }

    if rc != 0 || port == 0 {
      return .failure(
        NSError(
          domain: "com.nodedeck.app.engine",
          code: Int(rc),
          userInfo: [
            NSLocalizedDescriptionKey: "nodedeck_mobile_engine_start failed with code \(rc)"
          ]
        )
      )
    }

    let token = String(cString: tokenBuf)
    return .success([
      "baseUrl": "http://127.0.0.1:\(port)",
      "port": Int(port),
      "token": token,
    ])
  }

  /// Persists the iOS/iPadOS `device_id` in Keychain and seeds `stateDir/device_id`
  /// before `nodedeck-engine` starts so reinstalls / LiveContainer refreshes keep the
  /// exact same virtual IP instead of creating duplicate iPad entries.
  private func seedKeychainDeviceId(into stateDir: URL) {
    let service = "com.nodedeck.app.identity"
    let account = "ios_device_id"
    let fileURL = stateDir.appendingPathComponent("device_id")

    let readQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    if SecItemCopyMatching(readQuery as CFDictionary, &item) == errSecSuccess,
       let data = item as? Data,
       let kcId = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
       !kcId.isEmpty {
      try? kcId.write(to: fileURL, atomically: true, encoding: .utf8)
      return
    }

    let existingFileId = (try? String(contentsOf: fileURL, encoding: .utf8))?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedId: String
    if let existingFileId, !existingFileId.isEmpty {
      resolvedId = existingFileId
    } else {
      resolvedId = "ios-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())"
      try? resolvedId.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    if let data = resolvedId.data(using: .utf8) {
      let addQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecValueData as String: data,
        kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
      ]
      SecItemAdd(addQuery as CFDictionary, nil)
    }
  }

  /// Detects the primary private LAN IPv4 address (skipping loopback, utun/VPN,
  /// Apple AWDL, and Clash/sing-box fake-IP 198.18.x.x ranges) so LAN discovery
  /// and peer signaling work identically on real iPadOS and PlayCover.
  private static func detectPrimaryLanIPv4() -> String? {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
    defer { freeifaddrs(ifaddr) }

    var preferred: String?
    var fallback: String?
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let ptr = cursor {
      let flags = Int32(ptr.pointee.ifa_flags)
      let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
      let isLoopback = (flags & IFF_LOOPBACK) != 0
      if isUp && !isLoopback, let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
        let name = String(cString: ptr.pointee.ifa_name)
        if !name.hasPrefix("lo") && !name.hasPrefix("utun") && !name.hasPrefix("awdl")
          && !name.hasPrefix("llw") && !name.hasPrefix("bridge")
        {
          var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
          if getnameinfo(
            sa,
            socklen_t(sa.pointee.sa_len),
            &hostBuf,
            socklen_t(hostBuf.count),
            nil,
            0,
            NI_NUMERICHOST
          ) == 0 {
            let ip = String(cString: hostBuf)
            if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") && !ip.hasPrefix("198.18.")
              && !ip.hasPrefix("198.19.") && !ip.hasPrefix("10.99.")
            {
              if name == "en0" {
                preferred = ip
                break
              } else if fallback == nil {
                fallback = ip
              }
            }
          }
        }
      }
      cursor = ptr.pointee.ifa_next
    }
    return preferred ?? fallback
  }
}
