import UserNotifications

class NotificationManager {
    static let shared = NotificationManager()

    enum TranscriptionCompletion: String, CaseIterable {
        case complete = "Transcription complete"
        case copiedToClipboard = "Copied to clipboard"
    }

    private var permissionRequested = false

    private init() {}

    func requestPermission() {
        guard !permissionRequested else { return }
        permissionRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
            VTTLogger.log("notification permission", ["granted": granted])
        }
    }

    func sendTranscriptionComplete(_ completion: TranscriptionCompletion) {
        send(title: "Nimbus VTT", body: completion.rawValue)
    }

    func send(title: String, body: String) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = nil
            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(request) { _ in }
        }
    }
}
