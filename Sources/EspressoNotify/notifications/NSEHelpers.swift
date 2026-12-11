// Pure helper functions extracted from EspressoNotificationServiceBase
// for testability under swift test on macOS (UNNotificationServiceExtension itself cannot
// run in a macOS swift test host).
//
// `buildReceivedPayload` and `buildTrackURLRequest` are the testable helpers for the
// received-track call that the NSE fires.
//
// Placement: EspressoNotify (not EspressoNotifyServiceExtension) so that
//   - the test target (depends on Core) can import and test these helpers directly, and
//   - the NSE target (depends on Core) can call them without circular dependency.
//
// All functions are pure (no side effects, no async, no OS callbacks) and testable
// without any Apple notification framework instances.
//
// Design decisions:
//   - `parseMediaURL` validates that the value is a String AND that URL(string:) succeeds.
//     Empty strings produce nil (URL(string:"") is valid syntactically but semantically useless
//     — an empty URL cannot be downloaded).
//   - `parseNotificationId` mirrors the key-lookup order used by
//     NotificationCenterDelegateAdapter: camelCase "notificationId" is checked first,
//     then snake_case "notification_id" (both keys are valid).
//   - `parseBadge` / `shouldMutateBadge` are separate so the NSE can decide whether to
//     override the server-set badge: `shouldMutateBadge` returns false when the aps dict already
//     carries a badge value, true otherwise.
//   - `buildReceivedPayload` is a pure factory for the POST /v1/notifications/track body
//     used by both the NSE and a potential future app-foreground received path.
//     Uses JSONEncoder(.sortedKeys) for byte-exact determinism (required for store dedup).
//   - `buildTrackURLRequest` assembles the URLRequest so the NSE can unit-test URL path,
//     method, headers, and body without spinning up an actual URLSession.
//
// `makePinningDelegate(appGroupId:)` reads pins from App Group UserDefaults, so the NSE
// pin-propagation path is unit-testable on macOS without an extension host.
//
// Design: the NSE shares state with the app through an App Group, and it is crash-safe.
// Contract: notification_id keys, track endpoint.

import Foundation
import UserNotifications

// MARK: - NSEHelpers

/// Namespace for pure, testable helper functions used by
/// `EspressoNotificationServiceBase`.
///
/// Functions in this type have no side effects and can be exercised
/// in the macOS swift test host (no UIKit / UserNotifications runtime required).
package enum NSEHelpers {

    // MARK: - Media URL

    /// Extract and validate the `media_url` entry from an APNs `userInfo` dictionary.
    ///
    /// Returns `nil` when:
    /// - the key is absent,
    /// - the value is not a `String`,
    /// - the string is empty, or
    /// - `URL(string:)` fails (e.g. characters that cannot form a valid URL).
    ///
    /// - Parameter userInfo: The `UNNotificationContent.userInfo` dictionary.
    /// - Returns: A validated `URL` pointing to the media resource, or `nil`.
    package static func parseMediaURL(from userInfo: [AnyHashable: Any]) -> URL? {
        guard
            let rawString = userInfo["media_url"] as? String,
            !rawString.isEmpty,
            let url = URL(string: rawString),
            // Require an absolute URL with a scheme (http/https/file).
            // UNNotificationAttachment requires an absolute file URL at attachment time;
            // the NSE downloads the resource and rewrites to a local file URL, so the
            // original media_url must at minimum carry a valid network scheme.
            // This guard also rejects relative paths (no scheme) that would silently
            // produce a syntactically valid but semantically unusable URL object.
            url.scheme?.isEmpty == false
        else {
            return nil
        }
        return url
    }

    // MARK: - Image URL

    /// The image a push asks the extension to attach, read in this order:
    ///   1. `image` — the key the backend writes for APNs (fixture apns_image.json);
    ///   2. `fcm_options.image` — the key FCM puts at the top of the delivered payload;
    ///   3. `media_url` — the legacy key, kept as a fallback.
    ///
    /// A value that is not a string, is empty, is not an absolute `http` or `https` URL is skipped
    /// and the next key is tried, so a malformed `image` never hides a good `fcm_options.image`.
    /// Only network schemes qualify: a `file:` URL in a payload must never make the extension read
    /// a local file.
    package static func parseImageURL(from userInfo: [AnyHashable: Any]) -> URL? {
        let fcmImage = (userInfo["fcm_options"] as? [String: Any])?["image"]
        for candidate in [userInfo["image"], fcmImage, userInfo["media_url"]] {
            guard let raw = candidate as? String, !raw.isEmpty, let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.host?.isEmpty == false
            else { continue }
            return url
        }
        return nil
    }

    // MARK: - Notification ID

    /// Extract the notification identifier from an APNs `userInfo` dictionary.
    ///
    /// Checks camelCase `"notificationId"` first, then snake_case `"notification_id"`, and reads
    /// the value as a string of digits (what the backend sends) or as a number — see
    /// `NotificationID`.
    ///
    /// Returns `nil` when neither key is present or neither value is a usable id.
    ///
    /// - Parameter userInfo: The `UNNotificationContent.userInfo` dictionary.
    /// - Returns: The notification identifier as `UInt`, or `nil`.
    package static func parseNotificationId(from userInfo: [AnyHashable: Any]) -> UInt? {
        NotificationID.parse(from: userInfo)
    }

    // MARK: - APS dictionary

    /// Extract the `aps` sub-dictionary from an APNs `userInfo` payload.
    ///
    /// Returns `nil` when the key is absent or the value is not a `[String: Any]` dict.
    ///
    /// - Parameter userInfo: The `UNNotificationContent.userInfo` dictionary.
    /// - Returns: The `aps` payload dictionary, or `nil`.
    package static func extractAps(from userInfo: [AnyHashable: Any]) -> [String: Any]? {
        return userInfo["aps"] as? [String: Any]
    }

    // MARK: - Badge helpers

    /// Read the `badge` integer from an APNs `aps` payload dictionary.
    ///
    /// Returns `nil` when:
    /// - `apsPayload` is `nil`,
    /// - the `"badge"` key is absent, or
    /// - the value cannot be cast to `NSNumber`.
    ///
    /// Returns `0` when the payload explicitly sets badge to 0 (clear badge intent).
    ///
    /// - Parameter apsPayload: The `aps` sub-dictionary from `userInfo["aps"]`.
    /// - Returns: The badge integer, or `nil` if not present.
    package static func parseBadge(apsPayload: [String: Any]?) -> Int? {
        guard
            let aps = apsPayload,
            let badgeNumber = aps["badge"] as? NSNumber
        else {
            return nil
        }
        return badgeNumber.intValue
    }

    /// Determine whether the badge of a push is the NSE's to set.
    ///
    /// An `aps.badge` the server sent stands: the system shows that value, and the NSE only keeps it as
    /// the count in the App Group. Without an `aps.badge` the badge is the NSE's to set, and it sets it
    /// only from an `espresso_badge_increment` that the push carries, added to the count kept in the
    /// App Group. A push with neither leaves the badge unchanged: the NSE never raises it on its own.
    /// Host apps that need other badge management should call `EspressoNotify.setBadgeCount()` from the
    /// foreground or put `aps.badge` in the push payload.
    ///
    /// This helper answers only the first half of that rule, whether `aps.badge` is present:
    /// it returns `false` (do NOT mutate) when `apsPayload` contains a `"badge"` key, and `true`
    /// (may mutate) when the key is absent or `apsPayload` is `nil`.
    ///
    /// - Parameter apsPayload: The `aps` sub-dictionary from `userInfo["aps"]`.
    /// - Returns: `true` if badge mutation is permitted; `false` if the server already set it.
    package static func shouldMutateBadge(apsPayload: [String: Any]?) -> Bool {
        guard let aps = apsPayload else { return true }
        return aps["badge"] == nil
    }

    // MARK: - Thread identifier / grouping helpers

    /// The default `UNNotificationContent.threadIdentifier` used when the push payload
    /// does not carry a `"thread_id"` key.
    ///
    /// Setting `threadIdentifier` groups notifications in the iOS Notification Center by
    /// conversation/thread. When the server omits `thread_id`, all
    /// notifications from this SDK fall back to this sentinel group so they remain visually
    /// grouped together rather than appearing as unrelated single notifications.
    package static let defaultThreadIdentifier = "com.espresso.notify.default"

    /// Extract the raw `"thread_id"` string from an APNs `userInfo` dictionary.
    ///
    /// Returns `nil` when:
    /// - the `"thread_id"` key is absent,
    /// - the value is not a `String`, or
    /// - the string is empty.
    ///
    /// Callers that need a non-nil value should use `resolveThreadIdentifier(from:)` which
    /// falls back to `defaultThreadIdentifier`.
    ///
    /// - Parameter userInfo: The `UNNotificationContent.userInfo` dictionary.
    /// - Returns: The thread identifier string, or `nil`.
    package static func parseThreadId(from userInfo: [AnyHashable: Any]) -> String? {
        guard
            let raw = userInfo["thread_id"] as? String,
            !raw.isEmpty
        else {
            return nil
        }
        return raw
    }

    /// Resolve the `UNNotificationContent.threadIdentifier` to set on a notification.
    ///
    /// Order: `aps.thread-id` (what the backend writes), then the custom
    /// `thread_id` key, then `defaultThreadIdentifier`, so every SDK notification without a
    /// thread still groups together.
    ///
    /// Used by both the delegate adapter (`willPresent`) and the NSE base class.
    ///
    /// **apns-collapse-id note**: For notification replacement/collapse (de-duplication on
    /// the APNs side), configure `apns-collapse-id` in the backend push payload
    /// (multi-provider APNs dispatch). This is a server-side APNs header — the iOS
    /// SDK cannot set or read `apns-collapse-id` after delivery; it is not client-settable.
    ///
    /// - Parameter userInfo: The `UNNotificationContent.userInfo` dictionary.
    /// - Returns: A non-nil thread identifier string (payload value or the SDK default).
    package static func resolveThreadIdentifier(from userInfo: [AnyHashable: Any]) -> String {
        if let threadId = extractAps(from: userInfo)?["thread-id"] as? String, !threadId.isEmpty {
            return threadId
        }
        return parseThreadId(from: userInfo) ?? defaultThreadIdentifier
    }

    /// The thread identifier the extension delivers `content` with. The system has already copied
    /// `aps.thread-id` into `content.threadIdentifier`; when it is set the extension keeps it and
    /// never overwrites it with a constant. Otherwise `resolveThreadIdentifier(from:)`.
    package static func threadIdentifier(for content: UNNotificationContent) -> String {
        content.threadIdentifier.isEmpty ? resolveThreadIdentifier(from: content.userInfo) : content.threadIdentifier
    }

    // MARK: - trackReceived helpers

    /// Build the JSON body for `POST /v1/notifications/track` with `event:"received"`.
    ///
    /// This is the **testable extraction** required because the NSE cannot be
    /// unit-tested directly (requires an iOS runtime + extension host), so the payload
    /// construction is isolated here as a pure function.
    ///
    /// The body is encoded with `JSONEncoder(.sortedKeys)` to produce a **deterministic**
    /// byte sequence — required for `EspressoStore.enqueue`'s byte-exact dedup to work
    /// correctly when the NSE fires and the host app later retries from the offline queue.
    ///
    /// Contract: `{ "event": "received", "notification_id": <UInt>, "push_token": "<String>" }`
    ///
    /// - Parameters:
    ///   - notificationId: The notification's backend identifier. In practice received events
    ///     always have nid > 0; nid:0 is the `app_opened` sentinel and should not appear here,
    ///     but is not rejected by this function (the server handles sentinel correlation).
    ///   - pushToken:      The device's APNs push token hex string. Empty string is accepted
    ///     as a fallback (mirrors `EventTracker`'s nil-token fallback).
    /// - Returns: The serialised JSON `Data`, or `nil` if encoding fails (should not happen
    ///   in practice — all fields are Swift value types with no custom encoding).
    package static func buildReceivedPayload(notificationId: UInt, pushToken: String) -> Data? {
        // Private Encodable struct keeps field ordering alphabetical at the struct level;
        // JSONEncoder .sortedKeys then re-orders alphabetically in the output JSON to guarantee
        // byte-identical output regardless of Swift version or platform.
        struct ReceivedPayload: Encodable {
            let event: String           // "received"
            let notification_id: UInt
            let push_token: String
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(
            ReceivedPayload(
                event: "received",
                notification_id: notificationId,
                push_token: pushToken
            )
        )
    }

    // MARK: - NSE pin-propagation helper

    /// Read TLS pin hashes from App Group `UserDefaults` and return a `PinningDelegate`.
    ///
    /// This is the **testable extraction** of the pin-propagation path inside
    /// `EspressoNotificationServiceExtension.makeNetworkSession(appGroupId:)`.
    /// Extracting it here lets macOS unit tests exercise the path without instantiating
    /// an actual `UNNotificationServiceExtension` host, which is not available outside an iOS
    /// runtime / device.
    ///
    /// ## Stored keys (written by `EspressoNotify.initialize` in the host app)
    /// | Key                  | Type       | Written by                  |
    /// |----------------------|------------|-----------------------------|
    /// | `"espresso.pins"`    | `[String]` | `EspressoNotify.initialize` Core  |
    /// | `"espresso.pinnedHost"` | `String` | `EspressoNotify.initialize` Core  |
    ///
    /// ## Fail-open contract
    /// Returns `nil` when:
    /// - `appGroupId` is `nil`,
    /// - `UserDefaults(suiteName:)` returns `nil` (App Group not provisioned / wrong suiteName),
    /// - `"espresso.pins"` is absent or empty.
    ///
    /// A `nil` return means "use default OS trust" — NOT "cancel the request". The caller
    /// creates a plain `URLSession` when this returns `nil`.
    ///
    /// This function NEVER throws.
    ///
    /// - Parameter appGroupId: The App Group identifier configured via `EspressoConfig.appGroupId`.
    /// - Returns: A `PinningDelegate` ready to inject into `URLSession(configuration:delegate:)`,
    ///            or `nil` when no pins are available.
    package static func makePinningDelegate(appGroupId: String?) -> PinningDelegate? {
        guard let groupId = appGroupId,
              let rawPins = UserDefaults(suiteName: groupId)?.array(forKey: "espresso.pins") as? [String],
              !rawPins.isEmpty
        else { return nil }
        let host = UserDefaults(suiteName: groupId)?.string(forKey: "espresso.pinnedHost")
                    ?? "api.espressonotify.com"
        return EspressoPinning.makeDelegate(pins: rawPins, host: host)
    }

    /// Build a `URLRequest` for `POST /v1/notifications/track`.
    ///
    /// Extracted as a pure function for testability: the NSE's opportunistic
    /// network call can be unit-tested without a live `URLSession`.
    ///
    /// Auth: `Authorization: Bearer <projectId>` (canonical auth table).
    ///
    /// Path note: `"v1/notifications/track"` (no leading slash) is passed to
    /// `appendingPathComponent` so that Foundation doesn't produce a double-slash
    /// (`"//v1/..."`) when the base URL has a trailing slash. See the regression note in
    /// `EspressoNotificationServiceExtension.swift`.
    ///
    /// - Parameters:
    ///   - baseURL:   The API base URL (e.g. `https://api.espressonotify.com`).
    ///   - projectId: The `pk_` public project key.
    ///   - body:      The JSON body produced by `buildReceivedPayload(notificationId:pushToken:)`.
    /// - Returns: A configured `URLRequest`, or `nil` if URL construction fails.
    package static func buildTrackURLRequest(
        baseURL: URL,
        projectId: String,
        body: Data,
        signer: (any RequestSigning)? = nil
    ) -> URLRequest? {
        // appendingPathComponent without a leading slash avoids the double-slash issue:
        // https://api.example.com + "v1/notifications/track"
        // → https://api.example.com/v1/notifications/track  ✓
        // NOT: https://api.example.com + "/v1/notifications/track"
        // → https://api.example.com//v1/notifications/track ✗ (some Foundation versions)
        let url = baseURL.appendingPathComponent("v1/notifications/track")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(projectId)", forHTTPHeaderField: "Authorization")
        request.setValue(EspressoNotify.sdkHeaderValue, forHTTPHeaderField: "X-Espresso-SDK")
        request.setValue("application/json",    forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        // The extension signs with the key the app shares through the Keychain access group.
        // Without a key (signing not enabled, group not shared) the request goes
        // unsigned: a project that requires signing refuses it, the extension keeps the event in
        // the queue file, and the app sends it signed.
        if let signer,
           let headers = try? signer.signHeaders(method: "POST", path: trackEndpoint, query: [:], body: body) {
            SigningHeaders.apply(headers, to: &request)
        }
        return request
    }

    /// The path of the track route, as the app queues and signs it.
    package static let trackEndpoint = "/v1/notifications/track"

    /// The signer the extension uses: the app's key from the shared Keychain access group, never a
    /// key of its own. `nil` when the device id is unknown (the app has not registered yet).
    package static func makeSigner(deviceId: String?, appGroupId: String) -> (any RequestSigning)? {
        guard let deviceId, !deviceId.isEmpty else { return nil }
        return SecureEnclaveRequestSigner(deviceId: deviceId, accessGroup: appGroupId, canCreateKey: false)
    }
}
