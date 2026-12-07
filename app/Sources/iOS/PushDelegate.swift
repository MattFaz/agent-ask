import UIKit
import UserNotifications

/// Registers for push alerts and handles the actions on them (reply, accept the recommendation, tap to open).
final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions _: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "reply", title: "Reply", options: [],
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Your answer")
        let accept = UNNotificationAction(identifier: "accept", title: "Accept recommendation", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "question", actions: [reply], intentIdentifiers: []),
            UNNotificationCategory(identifier: "question-rec", actions: [accept, reply], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            if granted { DispatchQueue.main.async { application.registerForRemoteNotifications() } }
        }
        return true
    }

    func application(_: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in
            Store.shared.pushToken = hex
            await Store.shared.refresh()
        }
    }

    func application(_: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("push registration failed: \(error)")
    }

    func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification) async
        -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }

    func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        guard let id = info["id"] as? String else { return }
        let store = await Store.shared
        switch response.actionIdentifier {
        case "reply":
            let text = (response as? UNTextInputNotificationResponse)?.userText ?? ""
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { await store.answer(id, text) }
        case "accept":
            if let rec = info["recommended"] as? String { await store.answer(id, rec) }
        case UNNotificationDefaultActionIdentifier:
            await MainActor.run {
                if info["kind"] as? String == "update" {
                    store.tab = .updates
                } else {
                    store.tab = .pending
                    store.selection = id
                }
            }
        default:
            break
        }
    }
}
