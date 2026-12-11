// Provisional authorization, interruptionLevel, setBadgeCount,
// silent push (content-available:1), UNNotificationPresentationOptions.
//
// Implements:
//   1. APNsProvider.requestProvisionalPermission() — adds .provisional to standard options
//      → delivers quietly to Notification Center without prompting; maps to .granted.
//   2. BadgeSettable protocol — testable seam for UNUserNotificationCenter.setBadgeCount (iOS 16+)
//      and the UIApplication.applicationIconBadgeNumber fallback (iOS 15).
//   3. EspressoNotify.setBadgeCount(_:) — public API, runtime dispatch on #available(iOS 16).
//   4. SilentPushHandler — recognises a content-available:1 push of Espresso for
//      EspressoNotify.handleRemoteNotification(userInfo:); it never reports `received`.
//   5. NotificationCapabilities — reports whether TLS pinning is active.
//   6. EspressoNotificationPresentation.foregroundOptions — [.banner, .list, .badge, .sound]
//      (.alert is deprecated since iOS 14 and must NOT be included).
//
// interruptionLevel context (informational; set by server via APNs payload, not by SDK):
//   .passive   — delivers to Notification Center, no sound/badge.
//   .active    — default; sound + badge.
//   .timeSensitive — breaks through Focus; requires com.apple.developer.usernotifications.time-sensitive
//   .critical  — bypasses mute/Focus; requires com.apple.developer.usernotifications.critical-alerts
//                (Apple-approved entitlement; SDK cannot grant this).
//   The SDK does NOT set interruptionLevel at send time — the server controls the APNs payload.
//
// Security notes:
//   - .critical bypasses mute/Focus/Do Not Disturb — only Apple-approved apps may use it.
//   - Provisional delivery is silent (no sound/badge) — genuinely useful for trial periods.
//   - silent push is throttled (~2-3/hr, non-guaranteed). NSE is the reliable received path.
//   - setBadgeCount should be driven server-side via aps.badge. Use SDK's setBadgeCount only for
//     client-initiated clears (e.g., on foreground entry). Do NOT mutate badge in NSE if aps.badge set.
//
// The interruption levels are Apple's UNNotificationInterruptionLevel; setBadgeCount needs iOS 16+.
// The server sets interruption-level, badge and content-available.

import Foundation
import UserNotifications

#if canImport(UIKit)
import UIKit
#endif

// MARK: - BadgeSettable (protocol seam for testing)

/// Abstraction over the badge-setting APIs.
///
/// Two separate methods model the iOS 16+ / iOS 15 split:
///  - `setBadgeCount(_:)` — UNUserNotificationCenter.setBadgeCount (iOS 16+), async throws
///  - `setFallbackBadge(_:)` — UIApplication.applicationIconBadgeNumber (deprecated iOS 17, fallback iOS 15)
///
/// The production implementation routes to whichever is appropriate at runtime via `#available(iOS 16,*)`.
/// Tests inject a `MockBadgeCenter` that records which path was exercised without needing UIKit.
protocol BadgeSettable: Sendable {
    /// Set the app icon badge using the modern async API (iOS 16+).
    func setBadgeCount(_ count: Int) async
    /// Set the app icon badge using the legacy synchronous setter (iOS 15 fallback).
    func setFallbackBadge(_ count: Int)
}

// MARK: - Live BadgeCenter (iOS)

#if canImport(UIKit)

/// Production conformance routing to the correct API based on iOS version at runtime.
final class LiveBadgeCenter: BadgeSettable, @unchecked Sendable {
    static let shared = LiveBadgeCenter()
    private init() {}

    func setBadgeCount(_ count: Int) async {
        if #available(iOS 16, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(count)
        } else {
            await MainActor.run {
                UIApplication.shared.applicationIconBadgeNumber = count
            }
        }
    }

    func setFallbackBadge(_ count: Int) {
        // This method exists for the protocol seam but on live iOS we always prefer setBadgeCount
        // which already handles the #available dispatch. This synchronous path is kept for
        // completeness and test-mock symmetry.
        Task { @MainActor in
            UIApplication.shared.applicationIconBadgeNumber = count
        }
    }
}

#else

/// macOS no-op (test host / SPM build on macOS — no UIKit).
final class LiveBadgeCenter: BadgeSettable, @unchecked Sendable {
    static let shared = LiveBadgeCenter()
    private init() {}
    func setBadgeCount(_ count: Int) async {}
    func setFallbackBadge(_ count: Int) {}
}

#endif

// MARK: - APNsProvider + requestProvisionalPermission

extension APNsProvider {

    /// Request provisional (quiet) push authorization.
    ///
    /// Provisional authorization delivers notifications silently to the Notification Center
    /// without asking the user first. The user can later promote or revoke the delivery.
    ///
    /// Adds `.provisional` to `[.alert, .badge, .sound]` before calling
    /// `UNUserNotificationCenter.requestAuthorization`. No dialog is shown; the system immediately
    /// grants provisional delivery.
    ///
    /// Returns `.granted` because provisional is a form of granted delivery
    /// (`UNAuthorizationStatus.provisional` → `.granted` in `mapAuthorizationStatus`).
    ///
    /// - Returns: `.granted` (provisional counts as granted); `.denied` if the user had previously
    ///            explicitly denied, in which case provisional is also denied.
    /// - Throws: Any error from the underlying `requestAuthorization` call.
    ///
    @discardableResult
    func requestProvisionalPermission() async throws -> EspressoNotifyPermissionStatus {
        try await requestPermission(options: [.alert, .badge, .sound, .provisional])
    }
}

// MARK: - EspressoNotify badge API

/// The public badge-count API lives on the `EspressoNotify` entry point (there is no
/// separate `EspressoSDK` namespace).
extension EspressoNotify {

    /// Set the app icon badge count.
    ///
    /// On iOS 16+: uses the modern `UNUserNotificationCenter.setBadgeCount(_:)` async API.
    /// On iOS 15: falls back to `UIApplication.applicationIconBadgeNumber` (deprecated iOS 17,
    /// but the only option on the iOS 15 floor).
    ///
    /// Prefer driving badge count from the server via `aps.badge`. Use this SDK method only
    /// for client-initiated clears (e.g., set to 0 when the app enters foreground).
    ///
    /// - Parameter count: The badge count to set. 0 clears the badge.
    public static func setBadgeCount(_ count: Int) async {
        await setBadgeCount(count, badgeCenter: LiveBadgeCenter.shared, appGroupId: runtime?.config.appGroupId)
    }

    /// Whether the negative-count warning was already logged (it is logged once per run).
    static let badgeWarning = LockedValue<Bool>(false)

    /// Test seam: same as `setBadgeCount(_:)` with an injectable `badgeCenter`
    /// (tests inject a `MockBadgeCenter` to exercise the seam without UIKit).
    static func setBadgeCount(_ count: Int, badgeCenter: any BadgeSettable, appGroupId: String? = nil) async {
        // A negative count is not a badge; it is ignored and the host hears about it once.
        guard count >= 0 else {
            if badgeWarning.withLock({ let first = !$0; $0 = true; return first }) {
                EspressoLog.warn("setBadgeCount ignored a negative count")
            }
            return
        }
        // The count the extension adds an increment to is the one the user sees.
        BadgeCount.write(count, appGroupId: appGroupId)
        if #available(iOS 16, *) {
            await badgeCenter.setBadgeCount(count)
        } else {
            badgeCenter.setFallbackBadge(count)
        }
    }
}

// MARK: - SilentPushHandler

/// Recognises the silent (`content-available:1`) pushes of Espresso Notify for
/// `EspressoNotify.handleRemoteNotification(userInfo:)`, and tracks nothing.
///
/// A silent push is NEVER reported as `received`: Apple throttles silent pushes
/// (about two or three an hour) and the Notification Service Extension does not run for them, so a
/// count would be a guess, and `received` stays what the extension saw on a visible push
/// (`EventTracker.trackReceived`). The first version of this handler enqueued a `received` event.
///
/// The host keeps its own `fetchCompletionHandler`: the SDK does not call it, so the host decides
/// the `UIBackgroundFetchResult`.
///
/// Silent push limitations (documented for callers):
///   - The system throttles silent pushes. Not guaranteed to wake the app.
///   - Background delivery requires "Remote notifications" in Background Modes capability.
///
enum SilentPushHandler {

    /// `true` when `userInfo` belongs to Espresso Notify, that is when it carries a notification id
    /// (`notificationId`, else `notification_id`, string or number); `false` for any other push, which
    /// the host handles itself.
    static func handle(userInfo: [AnyHashable: Any]) -> Bool {
        NotificationID.parse(from: userInfo) != nil
    }

    /// `true` when the push carries no `alert` (a visible push that also sets `content-available` is not silent).
    static func isSilent(userInfo: [AnyHashable: Any]) -> Bool {
        (userInfo["aps"] as? [AnyHashable: Any])?["alert"] == nil
    }
}

// MARK: - NotificationCapabilities

/// Describes the SDK's current protection state.
///
/// The critical-alerts and time-sensitive entitlement checks were removed: the SDK read
/// the keys from `Info.plist`, where entitlements are never stored, so both answers were always
/// `false`. An app that needs to know whether it holds those entitlements reads its own
/// provisioning profile.
///
struct NotificationCapabilities: Sendable {
    /// `true` when TLS certificate pinning is active.
    let pinningEnabled: Bool

    /// Snapshot of the current capabilities.
    static func current() -> NotificationCapabilities {
        NotificationCapabilities(pinningEnabled: EspressoPinning.pinningEnabled)
    }
}

// MARK: - EspressoNotificationPresentation

/// Constants for `UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:)`.
///
/// The recommended foreground presentation options for Espresso are:
///   `[.banner, .list, .badge, .sound]`
///
/// `.alert` is deprecated since iOS 14 and is intentionally excluded.
/// On iOS 14+ `.banner` and `.list` replace `.alert` for visible foreground presentation.
///
/// Usage (in your `UNUserNotificationCenterDelegate.willPresent` implementation):
/// ```swift
/// func userNotificationCenter(
///     _ center: UNUserNotificationCenter,
///     willPresent notification: UNNotification,
///     withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
/// ) {
///     completionHandler(EspressoNotificationPresentation.foregroundOptions)
/// }
/// ```
///
/// `EspressoNotificationDelegate` already completes with these options.
public enum EspressoNotificationPresentation {

    /// The recommended set of foreground presentation options.
    ///
    /// - `.banner`: Show the notification banner at the top of the screen.
    /// - `.list`:   Include the notification in Notification Center list.
    /// - `.badge`:  Update the app icon badge.
    /// - `.sound`:  Play the notification sound.
    ///
    /// `.alert` (rawValue 4) is intentionally excluded — deprecated iOS 14.
    @available(iOS 14, macOS 11, *)
    public static var foregroundOptions: UNNotificationPresentationOptions {
        [.banner, .list, .badge, .sound]
    }
}
