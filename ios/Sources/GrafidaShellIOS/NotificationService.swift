// Copyright (c) 2026 Nicholas K. Dionysopoulos. MIT; see LICENSE.

import Foundation
import UserNotifications

/// Local notifications over `UNUserNotificationCenter`. `requestPermission` shows the system prompt; so does `show` when the user has not
/// answered yet, as on macOS (the page then waits for the answer). A tap brings the app forward (the system does that) and queues the
/// notification's link like a deep link.
final class NotificationService: NSObject, UNUserNotificationCenterDelegate {
    enum Refusal: Error {
        case denied
        case failed(String)
    }

    private let center = UNUserNotificationCenter.current()
    private var limiter = NotificationRateLimiter()

    /// Gets the link of a tapped notification (main thread).
    var onLink: ((String) -> Void)?

    func install() {
        center.delegate = self
    }

    func status(completion: @escaping (NotificationRules.Permission) -> Void) {
        center.getNotificationSettings { settings in
            let permission = NotificationRules.permission(for: settings.authorizationStatus)
            DispatchQueue.main.async { completion(permission) }
        }
    }

    /// Shows the system prompt when the user has not answered yet; otherwise answers what `status` would.
    func requestPermission(completion: @escaping (NotificationRules.Permission) -> Void) {
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            self?.status(completion: completion)
        }
    }

    /// Main thread. Granted: shown. Not answered yet: the system prompt first, then shown only if the user allowed it (the desktop shell's
    /// macOS behaviour; the request waits for the answer). Denied: refused.
    func show(_ notification: NotificationRules.Prepared, completion: @escaping (Result<Void, Refusal>) -> Void) {
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }

                switch NotificationRules.showStep(for: NotificationRules.permission(for: settings.authorizationStatus)) {
                case .show:
                    self.add(notification, completion: completion)
                case .askFirst:
                    self.requestPermission { [weak self] permission in
                        guard let self else { return }

                        if NotificationRules.showStep(for: permission) == .show {
                            self.add(notification, completion: completion)
                        } else {
                            completion(.failure(.denied))
                        }
                    }
                case .refuse:
                    completion(.failure(.denied))
                }
            }
        }
    }

    /// Main thread: hands the notification to the system.
    private func add(_ notification: NotificationRules.Prepared, completion: @escaping (Result<Void, Refusal>) -> Void) {
        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default

        if let url = notification.url {
            content.userInfo = ["url": url]
        }

        let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)

        center.add(request) { error in
            DispatchQueue.main.async {
                completion(error.map { .failure(.failed($0.localizedDescription)) } ?? .success(()))
            }
        }
    }

    /// The 30-in-60-seconds rule; records the notification when it is admitted. Main thread.
    func admit() -> Bool {
        limiter.admit(at: Date())
    }

    // MARK: UNUserNotificationCenterDelegate

    /// Banners show while the app is frontmost too, as on the desktop.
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
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier,
           let url = response.notification.request.content.userInfo["url"] as? String {
            DispatchQueue.main.async { self.onLink?(url) }
        }

        completionHandler()
    }
}
