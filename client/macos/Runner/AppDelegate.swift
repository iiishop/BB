import Cocoa
import FlutterMacOS
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate {
  let notifications = BBUserNotifications()
  override init() {
    super.init()
    UNUserNotificationCenter.current().delegate = notifications
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

final class BBUserNotifications: NSObject, UNUserNotificationCenterDelegate {
  private var channel: FlutterMethodChannel?
  private let center = UNUserNotificationCenter.current()
  private weak var window: NSWindow?
  private var pendingActivation: String?
  private var listening = false
  private var attention: Int?
  private var nextRequest = 0
  private var requests: [String: Int] = [:]

  func attach(_ messenger: FlutterBinaryMessenger, window: NSWindow) {
    self.window = window
    let channel = FlutterMethodChannel(name: "bb/os_notifications", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      switch call.method {
      case "show":
        guard let args = call.arguments as? [String: Any],
              let id = args["id"] as? String, let body = args["body"] as? String else {
          result(FlutterError(code: "invalid_notification", message: nil, details: nil))
          return
        }
        self.show(id, body: body, urgent: args["urgent"] as? Bool == true)
      case "cancel":
        if let id = call.arguments as? String {
          self.requests.removeValue(forKey: id)
          self.center.removePendingNotificationRequests(withIdentifiers: [id])
          self.center.removeDeliveredNotifications(withIdentifiers: [id])
        }
      case "attention":
        if let token = self.attention { NSApp.cancelUserAttentionRequest(token) }
        self.attention = call.arguments as? Bool == true
          ? NSApp.requestUserAttention(.criticalRequest) : nil
      case "reveal":
        self.reveal()
      case "activatePending":
        self.listening = true
        result(self.pendingActivation)
        self.pendingActivation = nil
        return
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
    }
  }

  private func show(_ id: String, body: String, urgent: Bool) {
    nextRequest += 1
    let request = nextRequest
    requests[id] = request
    center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
      DispatchQueue.main.async {
        guard let self, self.requests[id] == request else { return }
        self.requests.removeValue(forKey: id)
        guard granted else { return }
        let content = UNMutableNotificationContent()
        content.title = "BB"
        content.body = body
        if !urgent { content.sound = .default }
        self.center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
      }
    }
  }

  private func reveal() {
    window?.deminiaturize(nil)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .list, .sound])
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let id = response.notification.request.identifier
    DispatchQueue.main.async {
      if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
        if self.listening { self.channel?.invokeMethod("activate", arguments: id) }
        else { self.pendingActivation = id }
      }
      completionHandler()
    }
  }
}
