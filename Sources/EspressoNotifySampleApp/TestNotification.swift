// Espresso Notify sample app - the test notification.
//
// A device that cannot receive a real push (the Simulator has no APNs token) can still show what a
// push looks like and how a tap comes back: this builds a LOCAL notification with the shape the
// server sends - a notification id, a deep link, two buttons and an image. Tapping it reaches the
// SDK exactly like a remote push would. To see the real thing on a device, send a test push from
// the dashboard (Notifications > Send test) with an image and two buttons.

import Foundation
@preconcurrency import UserNotifications
import ImageIO
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

enum TestNotification {

    /// The category of the two buttons. The SDK merges its own categories with the app's and only
    /// replaces the ones it registered, so an app category like this one is safe.
    static let categoryIdentifier = "sample_actions"
    static let openActionIdentifier = "open_offer"
    static let laterActionIdentifier = "remind_later"

    /// The id the local notification pretends to have. A real one comes from the server.
    static let notificationId: UInt = 42

    /// The deep link of the notification; its scheme is on the allow-list of `SampleConfig`.
    static let deepLink = "\(SampleConstants.urlScheme)://offers/42"

    static var category: UNNotificationCategory {
        UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [
                UNNotificationAction(identifier: openActionIdentifier, title: "Open offer", options: [.foreground]),
                UNNotificationAction(identifier: laterActionIdentifier, title: "Later", options: []),
            ],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
    }

    /// The payload keys the SDK reads (`notification_id` and `url`), as the server writes them.
    static var userInfo: [AnyHashable: Any] {
        ["notification_id": String(notificationId), "url": deepLink]
    }

    /// A solid-colour PNG, made in memory so the sample needs no bundled asset.
    static func pngData(side: Int = 96) -> Data? {
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(red: 0.43, green: 0.27, blue: 0.16, alpha: 1)      // espresso brown
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        #if canImport(UniformTypeIdentifiers)
        let type = UTType.png.identifier as CFString
        #else
        let type = "public.png" as CFString
        #endif
        guard let destination = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// The notification content: title, body, the image when it can be written, the two buttons.
    static func content() -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "Espresso Notify"
        content.body = "Tap the notification, or one of its buttons"
        content.sound = .default
        content.categoryIdentifier = categoryIdentifier
        content.userInfo = userInfo
        if let png = pngData() {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("espresso-sample-\(UUID().uuidString).png")
            if (try? png.write(to: file)) != nil,
               let attachment = try? UNNotificationAttachment(identifier: "image", url: file) {
                content.attachments = [attachment]
            }
        }
        return content
    }

    /// Schedule it `delay` seconds from now (long enough to put the app in the background).
    static func schedule(after delay: TimeInterval = 5) async throws {
        let center = UNUserNotificationCenter.current()
        center.getNotificationCategories { existing in
            center.setNotificationCategories(existing.union([category]))
        }
        let request = UNNotificationRequest(
            identifier: UUID().uuidString, content: content(),
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false))
        try await center.add(request)
    }
}
