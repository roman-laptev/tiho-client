import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow, UNUserNotificationCenterDelegate {
  private var notificationsChannel: FlutterMethodChannel?
  private var notificationsAuthorized = false
  private var fallbackBadgeCount = 0
  private var activationObserver: NSObjectProtocol?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)

    // Системные уведомления macOS (Notification Center).
    let channel = FlutterMethodChannel(
      name: "tiho/notifications",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "requestPermission":
        UNUserNotificationCenter.current().requestAuthorization(
          options: [.alert, .sound, .badge]
        ) { granted, error in
          DispatchQueue.main.async {
            self?.notificationsAuthorized = granted
            if let error = error {
              NSLog("Tiho notifications permission error: \(error.localizedDescription)")
            }
            result(granted)
          }
        }
      case "show":
        guard let args = call.arguments as? [String: Any],
              let title = args["title"] as? String,
              let body = args["body"] as? String else {
          result(FlutterError(
            code: "bad_args",
            message: "title and body are required",
            details: nil
          ))
          return
        }
        let chatId = args["chatId"] as? String ?? ""
        if self?.notificationsAuthorized != true {
          // macOS 27 не выдаёт разрешение на UNUserNotificationCenter
          // ad-hoc подписанным приложениям — используем Dock + звук + бейдж.
          self?.fallbackNotification()
          result(nil)
          return
        }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        if !chatId.isEmpty {
          content.userInfo = ["chatId": chatId]
        }
        let request = UNNotificationRequest(
          identifier: UUID().uuidString,
          content: content,
          trigger: nil
        )
        UNUserNotificationCenter.current().add(request) { [weak self] error in
          DispatchQueue.main.async {
            if let error = error {
              NSLog("Tiho notification show error: \(error.localizedDescription)")
              self?.fallbackNotification()
              result(nil)
            } else {
              result(nil)
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    notificationsChannel = channel
    UNUserNotificationCenter.current().delegate = self

    // При активации приложения сбрасываем бейдж-счётчик fallback-уведомлений.
    activationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.fallbackBadgeCount = 0
      NSApp.dockTile.badgeLabel = nil
    }

    super.awakeFromNib()
  }

  deinit {
    if let observer = activationObserver {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  /// Запасной сигнал, если системные уведомления недоступны (ad-hoc подпись):
  /// значок в Dock подпрыгивает, играет звук и появляется счётчик на иконке.
  ///
  /// Текст уведомления (title/body) в лог НЕ пишем: он расшифрованный,
  /// а системный лог macOS сохраняется на диск.
  private func fallbackNotification() {
    fallbackBadgeCount += 1
    NSApp.dockTile.badgeLabel = "\(fallbackBadgeCount)"
    NSSound(named: NSSound.Name("Glass"))?.play()
    NSApp.requestUserAttention(.criticalRequest)
    NSLog("Tiho fallback notification (badge=\(fallbackBadgeCount))")
  }

  // Показываем уведомление, даже если окно приложения в этот момент активно.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  // Клик по системному уведомлению — активируем приложение и открываем чат.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    if let chatId = response.notification.request.content.userInfo["chatId"] as? String {
      DispatchQueue.main.async {
        NSApp.activate(ignoringOtherApps: true)
        self.notificationsChannel?.invokeMethod(
          "notificationTap",
          arguments: ["chatId": chatId]
        )
      }
    }
    completionHandler()
  }
}
