// What the Notification Service Extension does to a push, in the core module so a unit test drives
// the same code the extension runs (the extension target cannot be started by `swift test`).
//
// In order: keep the thread, attach the image, apply the badge, and report `received`. Every step is best effort and
// none can stop the others: the extension class always delivers the notification afterwards.
//
// No App Group (edge case): the extension cannot reach the push token, so it reports
// nothing. It still keeps the thread and shows the image, and it logs ONE configuration warning per
// process (the extension has no config and so no log level: the warning is written at once).

import Foundation
import UserNotifications

package enum NSEProcessor {

    /// The Info.plist key of the extension target that names the App Group.
    package static let appGroupInfoKey = "EspressoAppGroupId"

    private static let warned = NSLock()
    nonisolated(unsafe) private static var didWarn = false

    /// The App Group id the extension reads from its own Info.plist, or `nil` (and one warning for
    /// the process) when it is not there.
    package static func appGroupId(in bundle: Bundle) -> String? {
        if let id = bundle.object(forInfoDictionaryKey: appGroupInfoKey) as? String, !id.isEmpty { return id }
        warnOnce()
        return nil
    }

    /// Log the missing-App-Group warning the first time only.
    package static func warnOnce() {
        let first: Bool = warned.withLock {
            defer { didWarn = true }
            return !didWarn
        }
        if first {
            EspressoLog.write(.warn,
                "the Notification Service Extension has no App Group: add \(appGroupInfoKey) with the group id to its "
                + "Info.plist and enable the same App Group on the app and the extension. The push is shown, but "
                + "`received` cannot be reported.")
        }
    }

    /// Forget that the warning was written (so a test can see it again).
    package static func resetWarning() { warned.withLock { didWarn = false } }

    /// Apply the push to `content` and report it.
    ///
    /// - Parameters:
    ///   - content: the mutable copy that is delivered; its thread and attachments are set here.
    ///   - userInfo: the payload.
    ///   - appGroupId: the extension's App Group, or `nil` when it has none.
    ///   - session: the (pinned) session that downloads the image.
    ///   - report: sends the `received` report for `(appGroupId, notificationId)`; not called without
    ///     an App Group or a notification id.
    package static func process(
        content: UNMutableNotificationContent?,
        userInfo: [AnyHashable: Any],
        appGroupId: String?,
        session: URLSession,
        report: (String, UInt) async -> Void
    ) async {
        // The system already copied `aps.thread-id` into `threadIdentifier`; keep it, else the
        // custom `thread_id`, else the SDK default. The extension is the only place that can
        // set it before delivery.
        if let content { content.threadIdentifier = NSEHelpers.threadIdentifier(for: content) }

        // `image` (APNs), `fcm_options.image` (FCM), then the legacy `media_url`.
        if let content, let imageURL = NSEHelpers.parseImageURL(from: userInfo),
           let file = await NSEImage.download(from: imageURL, session: session),
           let attachment = try? UNNotificationAttachment(identifier: "espresso-media-\(UUID().uuidString)", url: file, options: nil) {
            content.attachments = [attachment]
        }

        // Badge: an `espresso_badge_increment` is added to the count kept in the App Group and the
        // sum is the badge; an `aps.badge` the system shows itself, and only overwrites the stored count.
        if let badge = BadgeCount.apply(userInfo: userInfo, appGroupId: appGroupId), let content {
            content.badge = NSNumber(value: badge)
        }

        // `received` needs the token the app stored in the shared group.
        guard let notificationId = NSEHelpers.parseNotificationId(from: userInfo) else { return }
        guard let appGroupId else { warnOnce(); return }
        await report(appGroupId, notificationId)
    }
}
