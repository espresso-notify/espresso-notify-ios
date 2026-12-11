// LifecycleTracker: recordLifecycle (permission/subscription/identity)
//   → POST /v1/devices/lifecycle. SILENT best-effort.
//
// Design:
//   LifecycleTracker consolidates all lifecycle-event recording that is NOT subscription-
//   rotation (subscription rotation is handled by TokenRefreshObserver, which calls
//   store.enqueue("/v1/devices/lifecycle", ...) directly and is left unchanged).
//
//   Three kinds:
//     - "permission"   → permission.changed webhook; tracks push-auth-status transitions
//     - "identity"     → user.identified webhook; tracks ANONYMOUS↔IDENTIFIED transitions
//     - "subscription" → subscription.changed webhook; tracked by TokenRefreshObserver
//
//   All three share the same POST /v1/devices/lifecycle endpoint.
//   DO NOT confuse with POST /v1/devices/session — they are DIFFERENT.
//
//   Dedup strategies:
//     1. old == new → skip immediately (no store.shouldRecord call needed).
//     2. store.shouldRecord(kind, old, new) — in-process dedup set; same triple not enqueued twice.
//     3. Server idempotency via ON CONFLICT DO NOTHING handles cross-session duplicates.
//
//   Permission tracking:
//     `checkAndRecordPermissionChange(currentStatus:)` is called on every foreground activation.
//     LifecycleTracker holds `lastPermissionStatus` in an `AtomicBox` (thread-safe reference type)
//     so the struct can remain Sendable. On the FIRST call, `lastPermissionStatus` is nil —
//     this is treated as the transition from "unknown" → current, which is always enqueued
//     (nil old == nil new is covered by the `old == new` guard only when both are nil,
//     and we use optional comparison so `nil != "granted"`).
//
//   Identity tracking:
//     `recordIdentityLifecycle(old:new:)` is called by EspressoNotifyDevices.identify and EspressoNotifyDevices.unregister
//     after each successful mutation. The `old` value is the externalId that was in the store
//     BEFORE the mutation; `new` is the new value (nil = anonymous).
//
//   Payload:
//     { "kind": "<kind>", "push_token": "<current>", "from": "<old>", "to": "<new>" }
//     - push_token: snake_case, binding:"required" (400 if absent → dropped as terminal)
//     - device_id: NOT a field of the lifecycle request — excluded (contract-minimal)
//     - from/to: nil values are encoded as JSON null / omitted (see LifecyclePayload below)
//     - JSONEncoder(.sortedKeys) for byte-exact dedup in EspressoStore.enqueue
//
//   Security:
//     - Lifecycle endpoint is NOT exempt from the signature check — when
//       project has require_signing=true, requests are signed by the transport layer.
//     - No PII logged (push_token / external_id are never written to os.log here).
//

import Foundation

// MARK: - LifecyclePayload

/// Encodable payload for POST /v1/devices/lifecycle.
///
/// Fields are in alphabetical order so JSONEncoder's `.sortedKeys` produces the same
/// output regardless of the struct's property order — this ensures byte-exact dedup
/// in EspressoStore.enqueue works correctly when the same event is built twice.
///
/// `from` and `to` are encoded only when non-nil (CodingKeys + encodeIfPresent).
/// This matches the API contract: both fields have the required status "No".
private struct LifecyclePayload: Encodable {
    /// Unique per event: a retry from the queue carries the same id, so the server counts it once.
    let event_id: String
    let from: String?
    let kind: String
    let push_token: String   // snake_case — backend binding:"required"
    let to: String?

    enum CodingKeys: String, CodingKey {
        case event_id, from, kind, push_token, to
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(event_id,            forKey: .event_id)
        try c.encodeIfPresent(from,       forKey: .from)
        try c.encode(kind,                forKey: .kind)
        try c.encode(push_token,          forKey: .push_token)
        try c.encodeIfPresent(to,         forKey: .to)
    }
}

// MARK: - LifecycleTracker

/// Records push lifecycle transitions (permission / identity) as silent best-effort events.
///
/// `LifecycleTracker` is a `struct: Sendable`.  Mutable tracking state (lastPermissionStatus)
/// is held in an `AtomicBox<String?>` reference type so all copies share the same state.
///
/// Usage:
///   ```swift
///   // On foreground activation:
///   let status = await apns.getPermissionStatus()
///   await tracker.checkAndRecordPermissionChange(currentStatus: status.rawValue)
///
///   // After EspressoNotifyDevices.identify succeeds:
///   await tracker.recordIdentityLifecycle(old: oldExternalId, new: newExternalId)
///   ```
struct LifecycleTracker: Sendable {

    // MARK: - Dependencies

    private let store: EspressoStore

    // MARK: - Permission state tracking
    //
    // Thread-safe mutable reference: LifecycleTracker is a struct (Sendable), so it cannot hold
    // mutable state directly. AtomicBox wraps an NSLock-guarded optional string.
    // All copies of LifecycleTracker share the SAME AtomicBox instance — that is the intent:
    // the permission tracking state belongs to the SDK lifecycle, not any individual copy.
    private let _lastPermissionStatus: AtomicBox<String?>

    // MARK: - Init

    /// - Parameter store: The SDK's shared store actor (holds queue + identity state).
    init(store: EspressoStore) {
        self.store                  = store
        self._lastPermissionStatus  = AtomicBox(nil)
    }

    // MARK: - Permission lifecycle

    /// Record a push permission transition (e.g. undetermined → granted, granted → denied).
    ///
    /// Fires when the app-level push-authorization status changes.  Typical call sites:
    ///   - After `requestPermission()` returns (authorization just changed).
    ///   - On every foreground activation via `checkAndRecordPermissionChange(currentStatus:)`.
    ///
    /// Dedup: skipped when `old == new`.  In-process dedup via `store.shouldRecord` prevents
    /// the same triple being enqueued more than once per process lifetime.
    ///
    /// SILENT — never throws, never crashes the host app.
    ///
    /// - Parameters:
    ///   - old: Previous permission status string, or `nil` on first check.
    ///   - new: Current permission status string.
    func recordPermissionLifecycle(old: String?, new: String?) async {
        // Dedup: skip when old == new (both non-nil equal, or both nil).
        if old == new { return }
        await recordLifecycle(kind: "permission", old: old, new: new)
    }

    /// Check the current push permission status and record a lifecycle event if it changed.
    ///
    /// Call from `applicationDidBecomeActive` / `sceneDidBecomeActive` to detect permission
    /// changes that happened while the app was in the background (e.g., the user went to
    /// Settings and changed the notification permission).
    ///
    /// Uses an in-memory `lastPermissionStatus` so the SAME status repeated across successive
    /// foreground activations does NOT emit duplicate events.  The `store.shouldRecord` gate
    /// provides a second layer of in-process dedup.
    ///
    /// SILENT — never throws.
    ///
    /// - Parameter currentStatus: The current `EspressoNotifyPermissionStatus.rawValue` ("granted" / "denied" /
    ///   "undetermined").  Must be a canonical value from `APNsProvider.mapAuthorizationStatus`.
    func checkAndRecordPermissionChange(currentStatus: String) async {
        let last = _lastPermissionStatus.value
        // Update last known status BEFORE enqueueing so re-entrant calls (e.g. concurrent
        // foreground activations) don't double-enqueue.
        _lastPermissionStatus.value = currentStatus
        await recordPermissionLifecycle(old: last, new: currentStatus)
    }

    // MARK: - Identity lifecycle

    /// Record an identity transition (ANONYMOUS ↔ IDENTIFIED or re-identify).
    ///
    /// Call after `EspressoNotifyDevices.identify()` or `EspressoNotifyDevices.unregister()` succeeds:
    ///   - `identify(externalId)`:  `old` = previous externalId (or nil), `new` = externalId.
    ///   - `unregister()`:          `old` = previous externalId, `new` = nil (anonymous).
    ///   - Re-identify (new user):  `old` = prior externalId, `new` = new externalId.
    ///
    /// Dedup: skipped when `old == new`.  In-process dedup via `store.shouldRecord`.
    ///
    /// SILENT — never throws, never crashes the host app.
    ///
    /// - Parameters:
    ///   - old: Previous external_id, or `nil` when the device was anonymous.
    ///   - new: New external_id, or `nil` when unregistering to anonymous.
    func recordIdentityLifecycle(old: String?, new: String?) async {
        // Dedup: skip when old == new (both nil, or both equal non-nil string).
        if old == new { return }
        // For unregister→anonymous the `to` field must be present and
        // set to "" (empty string), NOT omitted. `encodeIfPresent(nil)` would omit the field
        // entirely; the Go backend currently decodes an absent `string` as "", but if `To`
        // is ever changed to `*string` the absence would no longer mean "anonymous".
        // Encoding "" explicitly keeps the payload contract-stable.
        let contractualNew = new ?? ""
        await recordLifecycle(kind: "identity", old: old, new: contractualNew)
    }

    // MARK: - Internal / shared lifecycle recorder

    /// Internal entry-point used by both permission and identity recording paths.
    ///
    /// Builds a `LifecyclePayload` with `push_token` from `store.lastToken` (fallback ""),
    /// encodes it with `.sortedKeys`, dedupes via `store.shouldRecord`, then calls
    /// `store.enqueue("/v1/devices/lifecycle", ...)` for silent offline-queue delivery.
    ///
    /// This method consolidates with `TokenRefreshObserver.recordLifecycle` in that both use
    /// the same `store.enqueue("/v1/devices/lifecycle", ...)` path.  TokenRefreshObserver
    /// handles "subscription" kind; LifecycleTracker handles "permission" and "identity".
    ///
    /// - Parameters:
    ///   - kind: One of "permission", "identity" (or "subscription" for TokenRefreshObserver).
    ///   - old:  Previous state value.
    ///   - new:  New state value.
    internal func recordLifecycle(kind: String, old: String?, new: String?) async {
        // The body is built with the push token the store holds when the event is queued; with
        // none yet the event waits for it and is never built with an empty one.
        // `event_id` is made once, so the event keeps it while it waits and across retries.
        let eventId = EventID.make()
        let make: @Sendable (String) -> Data? = { token in
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys  // byte-exact dedup in EspressoStore.enqueue
            return try? encoder.encode(LifecyclePayload(event_id: eventId, from: old, kind: kind, push_token: token, to: new))
        }

        // Enqueue as silent best-effort (recordLifecycle → SILENT).
        // The store handles offline persistence + backoff + retry. The write takes its place among the events asked
        // before it, so a switch of user that starts meanwhile counts it as asked before the switch.
        let store = self.store
        await store.pendingWrites.runAndWait {
            // In-process dedup: same (kind, old, new) triple only once per process lifetime.
            guard await store.shouldRecord(kind, old, new) else { return }
            await store.enqueueWhenTokenKnown(endpoint: "/v1/devices/lifecycle", make: make)
        }
    }
}

// MARK: - AtomicBox

/// Thread-safe mutable value wrapper for use in `struct: Sendable` types.
///
/// `LifecycleTracker` is a struct (Sendable) and cannot hold mutable state directly.
/// `AtomicBox` provides `NSLock`-guarded read/write so that all copies of the struct
/// share the same underlying value — enabling permission state tracking that spans
/// call-sites that may hold different copies of `LifecycleTracker`.
///
/// `@unchecked Sendable`: the `NSLock` protects all mutable access; Swift's concurrency
/// checker cannot see through the lock, so we annotate manually.
internal final class AtomicBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ initial: T) { _value = initial }

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
