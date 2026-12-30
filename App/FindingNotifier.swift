import Foundation
import UserNotifications

@MainActor
public enum FindingNotifier {
    public enum Authorization: Equatable, Sendable {
        case unavailable, notDetermined, allowed, denied

        public var description: String {
            switch self {
            case .unavailable: "Available in the packaged app"
            case .notDetermined: "Permission not requested"
            case .allowed: "Notifications allowed"
            case .denied: "Notifications are turned off for this app in System Settings"
            }
        }
    }

    private static var queued: [(title: String, body: String, findingID: UUID?, list: ActivityFilter?)] = []
    private static var pending: Task<Void, Never>?
    /// A loose binary from `swift run` has no bundle identifier. NotificationCenter raises if one is missing.
    private static var canNotify: Bool { Bundle.main.bundleIdentifier != nil }

    /// Routes notification clicks. Must run before launch finishes so a click that relaunches is not lost.
    static func install(open: @escaping @MainActor (UUID?, ActivityFilter?) -> Void) {
        guard canNotify else { return }
        NotificationRouter.shared.open = open
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
    }

    static func requestAuthorization() async -> Authorization {
        guard canNotify else { return .unavailable }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        return await authorization()
    }

    static func authorization() async -> Authorization {
        guard canNotify else { return .unavailable }
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral: return .allowed
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .unavailable
        }
    }

    /// Updates arriving together become one notification, so a scan cannot flood Notification Center.
    /// `list` is the list a click opens when the notification isn't about one finding.
    static func notify(title: String, body: String, findingID: UUID?, list: ActivityFilter? = nil) {
        guard canNotify else { return }
        queued.append((title, body, findingID, list))
        guard pending == nil else { return }
        pending = Task {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            let notices = queued
            queued = []; pending = nil
            let content = UNMutableNotificationContent()
            if notices.count == 1 {
                content.title = notices[0].title; content.body = notices[0].body
                if let id = notices[0].findingID { content.userInfo["findingID"] = id.uuidString }
                if let list = notices[0].list { content.userInfo["list"] = list.rawValue }
            } else {
                content.title = "Synology Drive Unstuckerator"
                content.body = "\(notices.count) files changed state. "
                    + notices.prefix(3).map { $0.title + ": " + $0.body }.joined(separator: "\n")
            }
            content.sound = .default
            content.threadIdentifier = "findings"
            // One identifier per file: a newer alert about the same file replaces its older one, but alerts
            // about other files stay in Notification Center. Batches get their own.
            let identifier = notices.count == 1 ? notices[0].findingID?.uuidString ?? UUID().uuidString : UUID().uuidString
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
    }
}

/// Opens Activity on the file a notification is about, and shows banners while a window is frontmost.
@MainActor
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    var open: @MainActor (UUID?, ActivityFilter?) -> Void = { _, _ in }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let info = response.notification.request.content.userInfo
        await open((info["findingID"] as? String).flatMap(UUID.init(uuidString:)), (info["list"] as? String).flatMap(ActivityFilter.init(rawValue:)))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
