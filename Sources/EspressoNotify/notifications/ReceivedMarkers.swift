// Who reports `received` for a visible push.
//
// The Notification Service Extension reports `received` for the pushes it runs on and leaves a
// marker `received:<id>` in the App Group, whatever the answer of the server was (an entry it could
// not send stays in the App Group queue and the app sends it at the next open). The app, when such a
// push arrives in the foreground (`willPresent`), reports `received` itself only when no marker
// exists for that id. The server counts an event once per (notification, token, event), so a late
// duplicate would be harmless; the marker keeps the common case at one request.

import Foundation

package enum ReceivedMarkers {

    /// Key of the marker list inside the App Group `UserDefaults`.
    package static let key = "espresso.received.markers"
    /// The most markers kept; the oldest are dropped first.
    package static let limit = 200

    package static func marker(for notificationId: UInt) -> String { "received:\(notificationId)" }

    /// Leave the marker for `notificationId` (called by the extension).
    package static func record(_ notificationId: UInt, appGroupId: String) {
        guard let defaults = UserDefaults(suiteName: appGroupId) else { return }
        var markers = defaults.stringArray(forKey: key) ?? []
        let name = marker(for: notificationId)
        guard !markers.contains(name) else { return }
        markers.append(name)
        if markers.count > limit { markers.removeFirst(markers.count - limit) }
        defaults.set(markers, forKey: key)
    }

    /// Whether the extension left a marker for `notificationId`.
    package static func contains(_ notificationId: UInt, appGroupId: String) -> Bool {
        guard let defaults = UserDefaults(suiteName: appGroupId) else { return false }
        return (defaults.stringArray(forKey: key) ?? []).contains(marker(for: notificationId))
    }
}

/// The one warning of `initialize` when the app has no App Group.
enum AppGroupMissingWarning {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var didWarn = false

    /// Write the warning the first time in the process only.
    static func warnOnce() {
        let first: Bool = lock.withLock {
            defer { didWarn = true }
            return !didWarn
        }
        if first {
            EspressoLog.write(.warn,
                "app_group_missing: no App Group is configured (EspressoConfig.appGroupId), so the Notification "
                + "Service Extension cannot report `received` for a push while the app is in the background.")
        }
    }

    /// Forget that the warning was written (so a test can see it again).
    static func reset() { lock.withLock { didWarn = false } }
}
