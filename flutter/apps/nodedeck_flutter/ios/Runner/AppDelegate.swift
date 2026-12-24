import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let engineQueue = DispatchQueue(label: "com.nodedeck.app.engine", qos: .userInitiated)
  private var engineChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    let channel = FlutterMethodChannel(
      name: "com.nodedeck.app/engine",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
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
}
