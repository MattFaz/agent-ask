import AppKit
import UserNotifications

/// Native notifications. Each question gets its own category so its choices show as buttons.
enum Notifier {
    static let center = UNUserNotificationCenter.current()

    static func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func syncCategories(_ questions: [Question]) {
        let cats = questions.map { q in
            var actions: [UNNotificationAction] = q.choices.enumerated().map { i, c in
                UNNotificationAction(identifier: "choice:\(i)", title: c == q.recommended ? "★ \(c)" : c)
            }
            actions.append(UNTextInputNotificationAction(
                identifier: "reply", title: "Reply", textInputButtonTitle: "Send", textInputPlaceholder: "Answer"))
            return UNNotificationCategory(identifier: "q-\(q.id)", actions: actions, intentIdentifiers: [])
        }
        center.setNotificationCategories(Set(cats))
    }

    static func post(_ q: Question) {
        let content = UNMutableNotificationContent()
        content.title = q.title
        content.subtitle = q.recommended.map { "\(q.source) · recommends \($0)" } ?? q.source
        content.body = String(q.body.prefix(200))
        content.sound = .default
        content.categoryIdentifier = "q-\(q.id)"
        if q.urgent { content.interruptionLevel = .timeSensitive }
        content.userInfo = ["id": q.id, "choices": q.choices]
        center.add(UNNotificationRequest(identifier: q.id, content: content, trigger: nil))
    }

    static func post(_ u: Update) {
        let content = UNMutableNotificationContent()
        content.title = u.title
        content.subtitle = u.source
        content.body = String(u.body.prefix(200))
        content.sound = .default
        content.threadIdentifier = u.source
        content.userInfo = ["id": u.id, "kind": "update", "source": u.source]
        center.add(UNNotificationRequest(identifier: "u-\(u.id)", content: content, trigger: nil))
    }

    static func remove(_ ids: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Notifier.center.delegate = self
        Notifier.requestPermission()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        guard let id = info["id"] as? String else { return done() }
        if info["kind"] as? String == "update" {
            Task { @MainActor in
                Store.shared.tab = .updates
                Store.shared.updateSource = info["source"] as? String ?? ""
                Store.shared.openMain?()
                NSApp.activate()
                done()
            }
            return
        }
        let choices = info["choices"] as? [String] ?? []
        let action = response.actionIdentifier
        Task { @MainActor in
            let store = Store.shared
            if let reply = response as? UNTextInputNotificationResponse, !reply.userText.isEmpty {
                await store.answer(id, reply.userText)
            } else if action.hasPrefix("choice:"), let i = Int(action.dropFirst(7)), choices.indices.contains(i) {
                await store.answer(id, choices[i])
            } else {
                store.selection = id
                store.openMain?()
                NSApp.activate()
            }
            done()
        }
    }
}
