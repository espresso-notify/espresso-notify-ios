// EspressoNotifyServiceExtension NSE base class.
//
// Design contract:
//   Without UNNotificationServiceExtension + App Group, both `received` tracking
//     and rich push (attachments) silently do not work. The NSE is the ONLY reliable path
//     for confirmed delivery on iOS for alert pushes with mutable-content:1.
//   The NSE MUST always call contentHandler — including in serviceExtensionTimeWillExpire
//     and in every error / catch branch. Failing to call contentHandler drops the
//     notification silently.
//
// What this class does:
//   1. Stores `contentHandler` + `bestAttemptContent` at the top of `didReceive`.
//   2. Reads the push_token from the App Group Keychain (NSE is a separate process;
//      `AppGroupKeychain.pushToken(forGroup:)` bridges via `kSecAttrAccessibleAfterFirstUnlock`).
//   3. If the payload names an image (`image`, else `fcm_options.image`, else `media_url`),
//      downloads it via a dedicated URLSession (at most 4 MB and 10 seconds, `NSEImage`) and wraps
//      it in a `UNNotificationAttachment` (offload heavy work).
//   4. Delivers the notification without the image when the download fails (graceful degradation).
//   5. Badge: adds `espresso_badge_increment` to the count kept in the App Group and sets
//      `bestAttemptContent.badge` to the sum; an `aps.badge` the server set is left to the system and
//      only overwrites the stored count.
//   6. Fires `trackReceived` by enqueueing on the App Group offline queue
//      AND posting an opportunistic network request within the ~30 s budget.
//   7. Crash-safety: the ENTIRE `didReceive` body is wrapped in a do/catch;
//      the catch block calls `contentHandler(best ?? request.content)` before re-throwing
//      (swallowed — never propagates to the OS). `serviceExtensionTimeWillExpire` also
//      always calls contentHandler.
//
// App Group Keychain notes:
//   - pushToken is stored by the host app with `kSecAttrAccessibleAfterFirstUnlock`
//     and `kSecAttrAccessGroup = appGroupId`.
//   - The NSE reads it via the same access group.
//   - If `appGroupId` is not configured or the token is absent (e.g. first-launch before
//     register), trackReceived is skipped (non-fatal; delivery still succeeds).
//
// Xcode setup for consumers (document in DocC and README):
//   1. Add a "Notification Service Extension" target in Xcode.
//   2. Set the Deployment Target to iOS 15+.
//   3. Link `EspressoNotifyServiceExtension` (SPM) or `EspressoNotify/ServiceExtension` (CocoaPods).
//   4. In the NSE `Info.plist`, ensure `NSExtensionPrincipalClass` points to your subclass.
//   5. Enable App Groups capability in BOTH the app target AND the NSE target with the SAME
//      group identifier (e.g. `group.com.yourcompany.notifications`).
//   6. Pass the same `appGroupId` to `EspressoConfig` in the host app.
//   7. Subclass `EspressoNotificationServiceBase` and optionally override `didReceive` to
//      add custom mutations, calling `super.didReceive(_:withContentHandler:)` FIRST.
//
// Backend refs:
//   - The track endpoint: POST /v1/notifications/track answers 204 and is idempotent

import Foundation

#if canImport(UserNotifications)
import UserNotifications
import EspressoNotify

// MARK: - EspressoNotificationServiceBase

/// Base class for a Notification Service Extension target.
///
/// Subclass this in your app's NSE target:
/// ```swift
/// import EspressoNotifyServiceExtension
///
/// final class NotificationService: EspressoNotificationServiceBase {
///     // Optional: override didReceive to add custom mutations AFTER calling super.
/// }
/// ```
///
/// See the Xcode setup steps in the file header above.
///
/// **Crash-safety guarantee**: This class ALWAYS calls `contentHandler`, even when:
/// - downloading media fails,
/// - reading the App Group Keychain fails,
/// - `serviceExtensionTimeWillExpire` fires (iOS is about to kill the NSE process).
///
/// - Important: Never let `didReceive` return without calling `contentHandler` — doing so
///   drops the notification silently. The `do/catch` in `didReceive` and the
///   `serviceExtensionTimeWillExpire` override enforce this invariant.
///
/// `@unchecked Sendable` is necessary because `UNNotificationServiceExtension` does not
/// formally conform to `Sendable`, but NSE instances are always used from the main thread
/// in the extension process — the Task spawned in `didReceive` captures `self` safely
/// because the NSE is effectively single-threaded (the OS calls our methods serially).
@available(iOS 15.0, macOS 10.14, *)
open class EspressoNotificationServiceBase: UNNotificationServiceExtension, @unchecked Sendable {

    // MARK: - Stored state (needed by serviceExtensionTimeWillExpire)

    /// The completion handler supplied by the OS. MUST be called exactly once,
    /// either in `didReceive` or in `serviceExtensionTimeWillExpire`.
    private var contentHandler: ((UNNotificationContent) -> Void)?

    /// Guard flag to ensure `contentHandler` is called at most once.
    ///
    /// Both `callContentHandler()` (called from the async Task in `didReceive`) and
    /// `serviceExtensionTimeWillExpire()` read `contentHandler`. Because this class is
    /// `@unchecked Sendable` there is no compiler-enforced mutual exclusion. Without this
    /// flag a race is possible: `serviceExtensionTimeWillExpire` reads `contentHandler`
    /// before `callContentHandler` has had a chance to nil it out, and both invoke the
    /// closure — Apple docs say the handler must be called exactly once, and on iOS 16+
    /// a second call crashes in debug builds.
    ///
    /// Fix: every call site checks `handlerCalled` first, then sets it to `true` before
    /// invoking the closure, so exactly one caller wins. Both sites run on the main thread
    /// in the NSE process (the OS calls our methods serially), so the write is safe.
    private var handlerCalled = false

    /// The mutable copy of the incoming notification content.
    /// All mutations (attachments, badge, title) are applied here.
    private var bestAttemptContent: UNMutableNotificationContent?

    /// The original (unmodified) notification content, kept for fallback delivery.
    /// Stored as an instance variable so the Task can read it from `self` rather
    /// than capturing it directly (Swift 6: `[AnyHashable: Any]` is non-Sendable).
    private var originalContent: UNNotificationContent?

    /// The userInfo dictionary extracted from the request content.
    /// Stored as an instance variable for the same Swift 6 Sendable reason.
    private var pendingUserInfo: [AnyHashable: Any]?

    // MARK: - URLSession for media download + track POST (pinned)

    /// URLSession used for BOTH media attachment downloads AND the track POST.
    ///
    /// Named `networkSession` (not `downloadSession`) because it serves two purposes:
    ///   1. Downloading rich-push media attachments (via `URLSession.download(from:)`).
    ///   2. Posting the `received` track event (via `URLSession.data(for:)` — see the
    ///      call site in `trackReceivedIfPossible`).
    ///
    /// The NSE has a limited execution budget (~30 s). A short-timeout session
    /// prevents the download from consuming the entire budget and leaving no time
    /// for `trackReceived`.
    ///
    /// The NSE runs in a SEPARATE process from the host app; it cannot share a
    /// URLSession (or its delegate) configured by the host app. This session is built in
    /// `didReceive` (synchronously, before spawning the Task) by `makeNetworkSession(appGroupId:)`
    /// which reads pinned SPKI hashes from the App Group UserDefaults (written by the host app at
    /// SDK init time — key "espresso.pins"). Both the media download and the track POST channel are
    /// protected by pinning. If no pins are stored (or the App Group is unavailable), the session
    /// falls back to default OS trust evaluation (fail-open, never throws).
    ///
    /// Stored as a var (not `lazy`) so it can be set synchronously in `didReceive` before any async
    /// work begins — avoiding Swift 6 strict-concurrency issues with `lazy var` in async contexts.
    /// Set once per NSE invocation and never mutated after `didReceive` returns.
    ///
    /// URLSession is Sendable in Swift 6 (thread-safe per Apple docs), so no annotation needed.
    private var networkSession: URLSession = URLSession(configuration: .ephemeral)

    /// Build a `PinningDelegate`-backed URLSession for the NSE.
    ///
    /// - If an App Group id is provided and the host app wrote pin hashes to
    ///   `UserDefaults(suiteName: appGroupId)?["espresso.pins"]`, those hashes are used.
    /// - If no pins are stored or the group is unavailable, returns a plain ephemeral session
    ///   (default-trust — fail-open, never crashes).
    ///
    /// This method NEVER throws and is crash-safe.
    private static func makeNetworkSession(appGroupId: String?) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest  = 15
        cfg.timeoutIntervalForResource = 25

        // Read pinned SPKI hashes from App Group UserDefaults via the testable NSEHelpers helper.
        // pin-propagation path extracted to NSEHelpers.makePinningDelegate so it can
        // be unit-tested on macOS without an extension host.
        let delegate: PinningDelegate? = NSEHelpers.makePinningDelegate(appGroupId: appGroupId)

        if let delegate {
            return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        } else {
            return URLSession(configuration: cfg)
        }
    }

    // MARK: - UNNotificationServiceExtension override: didReceive

    open override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler handler: @escaping (UNNotificationContent) -> Void
    ) {
        // Store handler + best copy at the very top so serviceExtensionTimeWillExpire
        // always has something to call contentHandler with, even if we crash mid-flight.
        contentHandler     = handler
        bestAttemptContent = request.content.mutableCopy() as? UNMutableNotificationContent

        // Store extracted values as instance vars — Swift 6 strict concurrency:
        // [AnyHashable: Any] and UNNotificationContent are not Sendable, so we cannot
        // capture them as local variables in the Task closure. Storing them on `self`
        // (which is @unchecked Sendable) avoids the data-race diagnostic while still
        // giving the Task access through `self`.
        originalContent = request.content
        pendingUserInfo  = request.content.userInfo

        // Build the pinned URLSession synchronously here (before the async Task)
        // so that the App Group id resolution and UserDefaults reads happen on the NSE serial
        // main thread (no concurrency issues). The Task captures `self` and reads
        // `self.networkSession` which is already fully initialized by this point.
        networkSession = Self.makeNetworkSession(appGroupId: resolveAppGroupId())

        // Kick off async work. The Task captures only `self` (an @unchecked Sendable class).
        Task { [weak self] in
            guard let self else { return }
            // Wrap the ENTIRE body in a do/catch.
            // Every branch that can exit must call contentHandler.
            do {
                try await self.processNotification()
            } catch {
                // Swallow — never propagate to the OS. Still deliver the notification.
            }
            // ALWAYS call contentHandler — success AND failure paths land here.
            // `bestAttemptContent` may have been partially mutated (e.g. title changed
            // but attachment failed). Deliver what we have.
            self.callContentHandler()
        }
    }

    // MARK: - UNNotificationServiceExtension override: serviceExtensionTimeWillExpire

    /// Called by the OS when the NSE is about to be killed due to budget expiry.
    ///
    /// MUST call `contentHandler` immediately with the best content we have.
    /// Any pending async work (download, track) is abandoned — delivery takes priority.
    open override func serviceExtensionTimeWillExpire() {
        // Deliver the best content we have, even if it's unmodified.
        // Try (in order): bestAttemptContent → originalContent → empty mutable content.
        // Calling contentHandler with an empty content is still better than not calling
        // it at all, which would silently drop the notification.
        //
        // `handlerCalled` guards against the double-call race: if the async Task's
        // `callContentHandler()` already fired, we skip here.  The NSE OS methods are
        // called on the main thread serially, so this flag is safe without a lock.
        guard !handlerCalled, let handler = contentHandler else {
            contentHandler     = nil
            bestAttemptContent = nil
            originalContent    = nil
            pendingUserInfo    = nil
            return
        }
        handlerCalled = true
        if let best = bestAttemptContent {
            handler(best)
        } else if let original = originalContent {
            handler(original)
        } else {
            handler(UNMutableNotificationContent())
        }
        // Clear stored references so they can be released (NSE memory is limited).
        contentHandler     = nil
        bestAttemptContent = nil
        originalContent    = nil
        pendingUserInfo    = nil
    }

    // MARK: - Private: core processing

    /// Performs all NSE mutations (media download, badge, trackReceived).
    ///
    /// Reads `self.pendingUserInfo` set in `didReceive` before the Task boundary.
    /// Throws on irrecoverable errors so `didReceive` can catch and still deliver
    /// via `callContentHandler`. Individual sub-steps that are non-critical (e.g.
    /// trackReceived network failure) are silently swallowed inside their helpers.
    private func processNotification() async throws {
        let groupId = resolveAppGroupId()
        // Thread, image and the `received` report are `NSEProcessor`, in the core module, where a
        // unit test drives the same code. Badge: an `aps.badge` is the server's; an
        // `espresso_badge_increment` is added to the count kept in the App Group.
        await NSEProcessor.process(
            content: bestAttemptContent,
            userInfo: pendingUserInfo ?? [:],
            appGroupId: groupId,
            session: networkSession
        ) { appGroupId, notificationId in
            await NSEReceivedReporter.report(
                notificationId: notificationId,
                appGroupId: appGroupId,
                session: self.networkSession,
                pushToken: { AppGroupKeychainReader.pushToken(forGroup: $0) },
                deviceId: { AppGroupKeychainReader.deviceId(forGroup: $0) },
                queueFile: NSEQueue.fileURL(inGroup: appGroupId),
                // The queue file holds a push token: seal it with the app's key from the shared group.
                queueCipher: AESGCMQueueCipher(storedKeyBase64: AppGroupKeychainReader.queueKey(forGroup: appGroupId))
            )
        }
    }

    // MARK: - Private: App Group ID resolution

    /// Resolve the App Group identifier for this NSE instance.
    ///
    /// Currently only one source is consulted:
    /// 1. `EspressoAppGroupId` key in the NSE bundle's `Info.plist`.
    ///    Consumers MUST add this key to the NSE target's `Info.plist` (not just
    ///    the host-app target's `Info.plist`, which the NSE process cannot read).
    ///
    /// Returns `nil` if not configured (trackReceived is skipped silently).
    ///
    /// Note: A `UserDefaults(suiteName:)` fallback was considered but cannot be
    /// implemented without already knowing the group identifier — making it circular.
    /// The correct migration path is to add `EspressoAppGroupId` to the NSE Info.plist.
    private func resolveAppGroupId() -> String? {
        // The key is `NSEProcessor.appGroupInfoKey` in the extension's own Info.plist; a missing one
        // logs one configuration warning and the push is still shown.
        NSEProcessor.appGroupId(in: .main)
    }

    // MARK: - Private: contentHandler delivery

    /// Call `contentHandler` with the best content available.
    ///
    /// Uses `self.originalContent` as the fallback when `bestAttemptContent` is nil.
    /// Clears stored references afterwards to free memory (NSE budget is limited).
    ///
    /// `handlerCalled` is checked before invoking the closure so that if
    /// `serviceExtensionTimeWillExpire` already fired (and won the race), this call
    /// becomes a safe no-op. See the `handlerCalled` property comment for the full
    /// rationale.
    private func callContentHandler() {
        guard !handlerCalled, let handler = contentHandler else {
            contentHandler     = nil
            bestAttemptContent = nil
            originalContent    = nil
            pendingUserInfo    = nil
            return
        }
        handlerCalled = true
        // Use bestAttemptContent if available; otherwise fall back to originalContent
        // (set in didReceive). If both are nil (should not happen in practice), produce
        // an empty mutable content so the OS still delivers something.
        if let best = bestAttemptContent {
            handler(best)
        } else if let original = originalContent {
            handler(original)
        } else {
            handler(UNMutableNotificationContent())
        }
        // Clear after single call — contentHandler must be called exactly once.
        contentHandler     = nil
        bestAttemptContent = nil
        originalContent    = nil
        pendingUserInfo    = nil
    }
}

// MARK: - AppGroupKeychainReader

/// Lightweight, NSE-safe reader for values stored in the App Group Keychain and
/// UserDefaults by the host app's `EspressoRuntime`.
///
/// - `pushToken`:  Written by the host app via `KeychainStore`
///                  with `kSecAttrAccessibleAfterFirstUnlock` + `kSecAttrAccessGroup`.
///                  Readable by the NSE without the host app running.
///
/// The base URL and the project key the report needs are non-secret and live in the shared App
/// Group defaults; `NSEReceivedReporter` (core module) reads them.
///
/// Security:
/// - The token is in the Keychain (encrypted, `afterFirstUnlock`). Not in UserDefaults.
enum AppGroupKeychainReader {

    /// Read the APNs push token from the shared App Group Keychain.
    ///
    /// - Parameter group: The App Group identifier (e.g. `"group.com.yourcompany.shared"`).
    /// - Returns: The hex push token string, or `nil` if not found.
    static func pushToken(forGroup group: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrAccount as String:      "espresso.pushToken",
            kSecAttrAccessGroup as String:  group,
            kSecReturnData as String:       true,
            kSecMatchLimit as String:       kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)
        else { return nil }
        return token
    }

    /// Read the key (base64) that seals the queue files, from the shared App Group Keychain.
    ///
    /// - Parameter group: The App Group identifier.
    /// - Returns: The base64 key, or `nil` if the app has not stored one.
    static func queueKey(forGroup group: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrAccount as String:      "espresso.queueKey",
            kSecAttrAccessGroup as String:  group,
            kSecReturnData as String:       true,
            kSecMatchLimit as String:       kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8)
        else { return nil }
        return key
    }

    /// Read the device id (the signed requests carry it as `X-KM-Device-Id`) from the shared
    /// App Group Keychain.
    ///
    /// - Parameter group: The App Group identifier.
    /// - Returns: The device id, or `nil` if the app has not stored one.
    static func deviceId(forGroup group: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrAccount as String:      "espresso.deviceId",
            kSecAttrAccessGroup as String:  group,
            kSecReturnData as String:       true,
            kSecMatchLimit as String:       kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let id = String(data: data, encoding: .utf8)
        else { return nil }
        return id
    }
}

#endif
