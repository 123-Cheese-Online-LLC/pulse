import Foundation
import UserNotifications

/// Mac notifications for things you'd otherwise miss: an update, a failed update, a tool Pulse can't read
/// anymore, Pulse hidden from the menu bar. Each id is sent once per launch so nothing repeats every refresh.
enum Notifier {
    private static var sent = Set<String>()
    static func post(id: String, title: String, body: String) {
        guard !sent.contains(id) else { return }
        sent.insert(id)
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }
}
