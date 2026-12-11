// EventTracker: trackOpen + trackClick → POST /v1/notifications/track
//   (also satisfies EspressoEventSink.trackDismissed).
// trackReceived: fires from the NSE via the same EventTracker + store path.
// trackAppOpened: sentinel {notification_id:0, event:"app_opened"} for
//   influenced-open correlation. Session-debounced.
// trackConversion: developer-invoked "converted" event, no amount. Completes the
//   6-event set.
//
// Contract:
//   - trackOpen:      event:"opened"  — user tapped notification body (UNNotificationDefaultActionIdentifier)
//   - trackClick:     event:"clicked" — user tapped a custom action button (any other actionIdentifier)
//   - trackDismissed: event:"dismissed" — user explicitly dismissed (UNNotificationDismissActionIdentifier)
//                     NOTE (honest limit): iOS only fires dismiss for the explicit ✕/"Clear"
//                     action, NOT for swipe-away. Documented limitation, not faked parity.
//
// All track* methods are SILENT (best-effort, never throw).
// They fire a Task that reads push_token from the store actor, encodes deterministic JSON
// (JSONEncoder sortedKeys required for store's byte-exact dedup), and calls store.enqueue.
//
// Payload schema (POST /v1/notifications/track):
//   { "notification_id": <UInt>, "event": "<string>", "push_token": "<string>" }
//
// NOTE: action_id travels only on "clicked" events, as the identifier of the tapped action
// button, and only when the identifier is valid (`EventValidation.isValidActionId`); every other
// event leaves it out of the body.
//
// push_token: the store's last token. An event created before the device has one waits for it
// (`EspressoStore.enqueueWhenTokenKnown`); nothing is ever queued or sent with an empty token.
//
// notification_id:0 is valid: it is the sentinel of app_opened, which is a separate method
// (trackAppOpened); 0 passes through unmodified.
//
// Determinism: JSONEncoder with .sortedKeys produces a stable byte sequence for a given
// (notification_id, push_token, event[, action_id]) combination. This is REQUIRED for
// the store's byte-exact dedup (store.enqueue skips events where (endpoint, body) is already
// in queue). JSONSerialization([String:Any]) does NOT guarantee key order.
//
// Crash-safety: the Task swallows all errors (store.enqueue itself never throws; the
// Task closure's do/catch covers defensive parsing steps). No propagation into the caller.
//
// EspressoEventSink conformance: `throws` methods are declared non-throwing on EventTracker
// itself (the protocol allows non-throwing conformances). This makes track* call sites in
// EspressoNotificationDelegate crash-safe: the do/catch in handleNotificationResponse
// has a real throwing call site to guard, and EventTracker's non-throwing conformance means
// the catch path is only taken if a future conformance actually throws.
//

import Foundation

// MARK: - TrackPayload (private, Encodable)

/// Private Encodable struct used to produce deterministic JSON for the track endpoint.
///
/// All fields are sorted alphabetically at the struct level, and JSONEncoder uses
/// `.sortedKeys` to guarantee stable byte order regardless of platform or Swift version.
/// This is required for store.enqueue's byte-exact dedup to work correctly.
///
/// `action_id` is the identifier of the action button a `clicked` event stands for; it is
/// `nil`, and so absent from the body, for every other event.
private struct TrackPayload: Encodable {
    /// The identifier of the tapped action button, only on `clicked`.
    let action_id: String?
    /// Matches the field name of the track API.
    let event: String
    /// `true` only on the `received` the SDK reports on a tap when nothing else did; absent otherwise.
    let implicit: Bool?
    let notification_id: UInt
    let push_token: String

    init(notificationId: UInt, event: String, pushToken: String, actionId: String? = nil, implicit: Bool? = nil) {
        self.implicit        = implicit
        self.action_id       = actionId
        self.notification_id = notificationId
        self.event           = event
        self.push_token      = pushToken
    }
}

// MARK: - EventTracker

/// Concrete implementation of `EspressoEventSink`.
///
/// Holds a reference to the SDK's `EspressoStore` actor, reads `lastToken` asynchronously,
/// encodes deterministic JSON, and calls `store.enqueue` — which persists and delivers
/// events via the offline queue with exponential-backoff retry.
///
/// All `track*` methods are non-throwing (`Sendable`):
///  - They spawn a `Task` (kept in `store.pendingWrites`) for the actor-isolated `lastToken` read.
///  - The task catches all errors internally; nothing propagates to the caller.
struct EventTracker: EspressoEventSink, Sendable {

    private let store: EspressoStore

    // MARK: - Session debounce for app_opened
    //
    // `applicationDidBecomeActive` / `sceneDidBecomeActive` fire on every foreground
    // activation, including control-center dismissal and incoming-call return. We must
    // emit exactly ONE `app_opened` event per "foreground session".
    //
    // `_firedThisSession` is a reference-type wrapper (AtomicFlag) so that EventTracker
    // can remain a `struct: Sendable` while still holding mutable shared state. The flag
    // is guarded by an `NSLock` rather than an actor because `trackAppOpened` must be
    // callable synchronously (non-async) from the app delegate callback, matching the
    // pattern used by `trackOpen`/`trackClick`.
    //
    // Lifecycle: the host must call `EspressoNotify.resetAppOpenedSession()` from
    // `applicationWillResignActive` / `sceneWillDeactivate` so that the *next*
    // foreground entry fires a fresh event. `EspressoNotify.trackAppOpened()` does NOT
    // auto-reset — the host is responsible for wiring the resign-active callback.
    // Repeated `didBecomeActive` calls within the same foreground session are no-ops.
    private let _sessionFlag: AtomicFlag

    /// - Parameter store: The SDK's shared `EspressoStore` actor.
    init(store: EspressoStore) {
        self.store = store
        self._sessionFlag = AtomicFlag()
    }

    // MARK: - EspressoEventSink

    /// Enqueue an `opened` event.
    ///
    /// Fires when the user tapped the notification body (`UNNotificationDefaultActionIdentifier`).
    /// SILENT — never throws, never crashes the host app.
    func trackOpen(_ notificationId: UInt) {
        enqueueTrack(notificationId: notificationId, event: "opened")
    }

    /// Enqueue a `dismissed` event.
    ///
    /// Fires when the user explicitly dismissed the notification
    /// (`UNNotificationDismissActionIdentifier` — i.e. the ✕ / "Clear" button).
    ///
    /// NOTE: iOS does NOT provide a callback for swipe-away. This method only fires
    /// for the explicit dismiss action. Documented honest limitation — not faked parity.
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackDismissed(_ notificationId: UInt) {
        enqueueTrack(notificationId: notificationId, event: "dismissed", spread: true)
    }

    /// Enqueue a `clicked` event.
    ///
    /// Fires when the user tapped a custom notification action button.
    ///
    /// The `action` identifier travels as `action_id`. An identifier the server
    /// would refuse (empty, over 64 characters, a control or format character) is left out, so the
    /// click is still counted instead of the whole event being refused.
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackClick(_ notificationId: UInt, action: String) {
        enqueueTrack(notificationId: notificationId, event: "clicked",
                     actionId: EventValidation.isValidActionId(action) ? action : nil)
    }

    /// Enqueue a `received` event.
    ///
    /// Records confirmed notification delivery.
    ///
    /// **Honest iOS limits**:
    /// - Only reliable when fired from a `UNNotificationServiceExtension` (NSE) on an
    ///   alert push that carries `mutable-content:1`.
    /// - Silent pushes (`content-available:1`) are throttled by Apple (~<2-3/hr) and the
    ///   NSE is NOT invoked for them — `received` cannot be tracked for silent pushes.
    /// - App-dead state without NSE: no delivery callback exists. Received may undercount.
    ///
    /// This method provides the same offline-queue path used by `trackOpen`/`trackClick`
    /// so the NSE can use a single consistent store path (via the `NSEQueue` file the store merges).
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackReceived(_ notificationId: UInt) {
        enqueueTrack(notificationId: notificationId, event: "received", spread: true)
    }

    /// Enqueue the implicit `received` of a tap: `implicit: true`, not delayed, so it is queued before the
    /// `opened` that follows it.
    func trackReceivedImplicit(_ notificationId: UInt) {
        enqueueTrack(notificationId: notificationId, event: "received", implicit: true)
    }

    /// Enqueue an `app_opened` sentinel event for influenced-open correlation.
    ///
    /// Posts `{notification_id:0, event:"app_opened", push_token}` to
    /// `POST /v1/notifications/track`. The backend correlates
    /// against recent sends to this `push_token` within the last 30 minutes.
    ///
    /// **Key invariants:**
    /// - `notification_id` is ALWAYS `0` — the sentinel. The client never sends a real
    ///   notification ID for `app_opened`. Server correlation uses `push_token`.
    /// - The client NEVER sends a window/timestamp field — the 30-min window is
    ///   hardcoded server-side.
    /// - Session-debounced: `_sessionFlag` ensures at most one event fires per foreground
    ///   session. Repeated `didBecomeActive` calls (control-center, incoming call, etc.)
    ///   within the same session are silently dropped.
    /// - A direct `opened` event (user tapped the notification) suppresses influenced-open
    ///   credit server-side.
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackAppOpened() {
        // Session debounce: first call sets the flag and fires; subsequent calls are no-ops
        // until resetAppOpenedSession() clears the flag.
        guard _sessionFlag.testAndSet() else { return }
        enqueueTrack(notificationId: 0, event: "app_opened")
    }

    /// Reset the per-session debounce flag so the next `trackAppOpened()` call fires.
    ///
    /// Call this when the host detects a genuine background→foreground transition
    /// (i.e. `applicationWillEnterForeground` / `sceneWillEnterForeground`), BEFORE
    /// forwarding the subsequent `applicationDidBecomeActive` / `sceneDidBecomeActive`
    /// to `trackAppOpened()`.
    ///
    /// The `EspressoNotify.trackAppOpened()` facade handles this reset internally so that
    /// hosts wiring through the facade get the correct session semantics automatically.
    func resetAppOpenedSession() {
        _sessionFlag.reset()
    }

    /// Enqueue a `converted` event.
    ///
    /// Developer-invoked conversion event. There is no OS callback for conversions —
    /// the host app calls this explicitly when a meaningful business outcome occurs
    /// (purchase, sign-up, etc.) attributable to a push notification. It carries no amount:
    /// revenue goes from the customer's server to `POST /v1/conversions`.
    ///
    /// Waits for the push token when the device has none yet (never built with an empty one).
    ///
    /// SILENT — never throws, never crashes the host app.
    func trackConversion(notificationId: UInt) {
        let s = store
        let id = Int(clamping: notificationId)
        let make: @Sendable (String) -> Data? = { token in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(ConversionPayload(event: "converted", notification_id: id, push_token: token))
        }
        s.pendingWrites.run { await s.enqueueWhenTokenKnown(endpoint: "/v1/notifications/track", make: make) }
    }

    // MARK: - Private

    /// Build the deterministic JSON payload and queue it through `store.enqueueWhenTokenKnown`:
    /// at once when the device has a push token, else as soon as it has one. The body is never
    /// built with an empty token.
    ///
    /// `JSONEncoder` with `.sortedKeys` produces a stable byte sequence required by
    /// `store.enqueue`'s byte-exact dedup guard.
    private func enqueueTrack(notificationId: UInt, event: String, spread: Bool = false, actionId: String? = nil,
                              implicit: Bool? = nil) {
        let s = store
        let make: @Sendable (String) -> Data? = { token in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(TrackPayload(notificationId: notificationId, event: event, pushToken: token,
                                                    actionId: actionId, implicit: implicit))
        }
        // `received` and `dismissed` wait a random 0 to 30 s and travel in batches.
        s.pendingWrites.run { await s.enqueueWhenTokenKnown(endpoint: "/v1/notifications/track", spread: spread, make: make) }
    }

    // MARK: - Custom events and conversions

    /// Queue a business event of the app ("signed_up", "order.completed"): it drives journeys and
    /// is never counted on a notification. The name must pass `EventValidation.isValidCustomEventName`.
    /// The event carries its own `event_id`, so a retry from the queue is counted once, and no
    /// notification id. Sent alone, never in a batch.
    ///
    /// SILENT — never throws; an invalid name sends nothing and goes to `onError` through the caller.
    func trackCustomEvent(_ name: String) {
        let s = store
        let eventId = EventID.make()
        let make: @Sendable (String) -> Data? = { token in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return try? encoder.encode(CustomEventPayload(event: name, event_id: eventId, push_token: token))
        }
        s.pendingWrites.run { await s.enqueueWhenTokenKnown(endpoint: "/v1/notifications/track", make: make) }
    }
}

/// `{event, event_id, push_token}`: a custom event.
private struct CustomEventPayload: Encodable {
    let event: String
    let event_id: String
    let push_token: String
}

/// `{event: "converted", notification_id, push_token}`: a conversion without an amount.
private struct ConversionPayload: Encodable {
    let event: String
    let notification_id: Int
    let push_token: String
}

// MARK: - EventValidation

/// The rules of the React Native SDK for what the app may send.
enum EventValidation {

    /// The six names of the delivery lifecycle: a custom event may not use them.
    static let reservedEventNames: Set<String> = ["opened", "clicked", "received", "dismissed", "converted", "app_opened"]

    /// 1 to 64 of letters, digits, `_`, `.`, `:` or `-`, starting with a letter or a digit
    /// (`/^[A-Za-z0-9][A-Za-z0-9_.:-]{0,63}$/`), and not a reserved name.
    static func isValidCustomEventName(_ name: String) -> Bool {
        guard !reservedEventNames.contains(name), !name.isEmpty, name.utf8.count <= 64 else { return false }
        func isAlphanumeric(_ byte: UInt8) -> Bool {
            (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A)
        }
        let bytes = Array(name.utf8)
        guard isAlphanumeric(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { isAlphanumeric($0) || $0 == 0x5F || $0 == 0x2E || $0 == 0x3A || $0 == 0x2D }
    }

    /// Whether `id` is an `action_id` the server takes (`validActionID`): 1 to 64 code points, none
    /// of them a control or format character. An identifier outside it would make the server refuse
    /// the whole event.
    static func isValidActionId(_ id: String) -> Bool {
        let scalars = id.unicodeScalars
        guard !scalars.isEmpty, scalars.count <= 64 else { return false }
        return !scalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }
    }

    /// The notification id of a conversion: digits only (`"8123"`), a positive integer that fits.
    /// `nil` for anything else.
    static func conversionNotificationId(_ value: String) -> Int? {
        guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }),
              let id = Int(value), id >= 1, id <= 9_007_199_254_740_991   // Number.MAX_SAFE_INTEGER
        else { return nil }
        return id
    }
}

// MARK: - AtomicFlag

/// Thread-safe boolean flag used for the `trackAppOpened` session-debounce.
///
/// `EventTracker` is a `struct: Sendable`, so it cannot hold mutable state directly.
/// `AtomicFlag` wraps an `NSLock`-guarded `Bool` in a reference type so the struct
/// can share it across copies (all copies of an `EventTracker` share the same session
/// state, which is the desired behaviour — the session belongs to the SDK, not to any
/// particular `EventTracker` instance).
///
/// `@unchecked Sendable`: the lock protects all mutable access; Swift's concurrency
/// checker cannot see through the `NSLock`, so we annotate manually.
internal final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool = false

    /// Sets the flag to `true` atomically.
    /// - Returns: `true` if the flag was `false` before this call (first caller wins);
    ///            `false` if the flag was already `true` (subsequent callers are no-ops).
    func testAndSet() -> Bool {
        lock.withLock {
            if _value { return false }
            _value = true
            return true
        }
    }

    /// Resets the flag to `false` so the next `testAndSet()` call succeeds.
    func reset() {
        lock.withLock { _value = false }
    }
}
