import Flutter
import UIKit
import Security
import DeviceCheck
import CoreTelephony
import Network

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var screenshotEventSink: FlutterEventSink?
  private var screenshotObserver: NSObjectProtocol?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    let channel = FlutterMethodChannel(
      name: "com.cyberis.vortek/device_info",
      binaryMessenger: messenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "readOrCreateIosHardwareId":
        result(IosHardwareIdStore.readOrCreate())
      case "generateDeviceCheckToken":
        IosDeviceCheckToken.generate(result: result)
      case "readNetworkEnv":
        result(IosNetworkEnv.read())
      case "readSimInfo":
        result(IosSimInfo.read())
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let screenshotChannel = FlutterEventChannel(
      name: "com.cyberis.vortek/screenshot",
      binaryMessenger: messenger
    )
    screenshotChannel.setStreamHandler(ScreenshotStreamHandler(owner: self))
  }

  fileprivate func startScreenshotListening(events: @escaping FlutterEventSink) {
    screenshotEventSink = events
    if screenshotObserver != nil { return }
    screenshotObserver = NotificationCenter.default.addObserver(
      forName: UIApplication.userDidTakeScreenshotNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.screenshotEventSink?(nil)
    }
  }

  fileprivate func stopScreenshotListening() {
    if let observer = screenshotObserver {
      NotificationCenter.default.removeObserver(observer)
      screenshotObserver = nil
    }
    screenshotEventSink = nil
  }
}

private class ScreenshotStreamHandler: NSObject, FlutterStreamHandler {
  weak var owner: AppDelegate?

  init(owner: AppDelegate) {
    self.owner = owner
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    owner?.startScreenshotListening(events: events)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    owner?.stopScreenshotListening()
    return nil
  }
}

enum IosDeviceCheckToken {
  static func generate(result: @escaping FlutterResult) {
    guard DCDevice.current.isSupported else {
      result(nil)
      return
    }
    DCDevice.current.generateToken { data, error in
      if error != nil {
        result(nil)
        return
      }
      guard let data = data else {
        result(nil)
        return
      }
      result(data.base64EncodedString())
    }
  }
}

/// Keychain-backed hardware id: survives typical app reinstall; factory reset still clears it.
enum IosHardwareIdStore {
  private static let service = "com.cyberis.vortek.device"
  private static let account = "hardware_id"

  static func readOrCreate() -> String {
    if let existing = read(), !existing.isEmpty {
      return existing
    }
    let fresh = UIDevice.current.identifierForVendor?.uuidString
      ?? UUID().uuidString
    _ = save(fresh)
    return fresh
  }

  private static func read() -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    guard status == errSecSuccess, let data = item as? Data else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }

  @discardableResult
  private static func save(_ value: String) -> Bool {
    guard let data = value.data(using: .utf8) else { return false }
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
    ]
    SecItemDelete(query as CFDictionary)
    var add = query
    add[kSecValueData as String] = data
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
  }
}

enum IosNetworkEnv {
  static func read() -> [String: Any?] {
    var vpnActive: Bool? = detectVpnViaProxy()
    var networkType = "unknown"

    let monitor = NWPathMonitor()
    let sem = DispatchSemaphore(value: 0)
    monitor.pathUpdateHandler = { path in
      if path.status == .satisfied {
        if path.usesInterfaceType(.wifi) {
          networkType = "wifi"
        } else if path.usesInterfaceType(.cellular) {
          networkType = "mobile"
        } else if path.usesInterfaceType(.wiredEthernet) {
          networkType = "ethernet"
        } else {
          networkType = "unknown"
        }
        if path.usesInterfaceType(.other) {
          vpnActive = vpnActive == true ? true : true
        }
      } else {
        networkType = "none"
      }
      sem.signal()
    }
    let queue = DispatchQueue(label: "im.network.env")
    monitor.start(queue: queue)
    _ = sem.wait(timeout: .now() + 0.4)
    monitor.cancel()

    return [
      "vpnActive": vpnActive,
      "networkType": networkType,
    ]
  }

  private static func detectVpnViaProxy() -> Bool? {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any],
          let scopes = settings["__SCOPED__"] as? [String: Any] else {
      return false
    }
    for key in scopes.keys {
      let lower = key.lowercased()
      if lower.contains("tap") || lower.contains("tun") || lower.contains("ppp") || lower.contains("ipsec") {
        return true
      }
    }
    return false
  }
}

enum IosSimInfo {
  static func read() -> [String: Any?] {
    let info = CTTelephonyNetworkInfo()
    var carrierName: String? = nil
    var mcc: String? = nil
    var mnc: String? = nil
    if #available(iOS 12.0, *) {
      if let providers = info.serviceSubscriberCellularProviders {
        for (_, carrier) in providers {
          let name = carrier.carrierName?.trimmingCharacters(in: .whitespacesAndNewlines)
          if let name, !name.isEmpty, name != "--" {
            carrierName = name
          }
          let mccVal = carrier.mobileCountryCode?.trimmingCharacters(in: .whitespacesAndNewlines)
          let mncVal = carrier.mobileNetworkCode?.trimmingCharacters(in: .whitespacesAndNewlines)
          if let mccVal, mccVal != "--", let mncVal, mncVal != "--" {
            mcc = mccVal
            mnc = mncVal
          }
        }
      }
    }
    var mccMnc: String? = nil
    if let mcc, let mnc {
      mccMnc = mcc + mnc
    }
    let simState: String
    if carrierName != nil || mccMnc != nil {
      simState = "READY"
    } else {
      simState = "UNKNOWN"
    }
    return [
      "simState": simState,
      "mccMnc": mccMnc,
      "carrierName": carrierName,
    ]
  }
}

