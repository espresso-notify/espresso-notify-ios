// Token-refresh observer: re-register every launch + APNs token rotation.
//
// Design:
//   - `onApnsToken(_:)` is the single entry-point called from APNsProvider.handleDidRegister.
//   - Same token as lastToken → idempotent re-register (no unregister, no lifecycle event).
//     This covers the "call registerForRemoteNotifications on every launch" pattern where the
//     system returns the cached token unchanged.
//   - New token, no prior known token → register only.
//   - New token with prior token known → EXPLICIT unregister(old) THEN register(new)
//     THEN recordLifecycle("subscription", old, new) — the explicit unregister is the
//     client-side complement to the server-side 410 reaping:
//       * Server reaping handles tokens that the APNs gateway reports as stale.
//       * The explicit unregister handles tokens that are still live on APNs but replaced on the device
//         (iCloud restore, app-data-clear, forced refresh) — situations where the server
//         would not see a 410 and would keep targeting the old token.
//       Together they eliminate stale-row accumulation in the push_tokens table.
//   - All three paths persist `new` as lastToken via store.setLastToken.
//   - recordLifecycle is SILENT (best-effort via store.enqueue — never throws).
//   - Lifecycle dedup: store.shouldRecord prevents the same (kind, old, new) triple from
//     being enqueued more than once per process lifetime (guards against rare double-fire
//     of didRegisterForRemoteNotificationsWithDeviceToken on iOS).
//
// Lifecycle payload:
//   POST /v1/devices/lifecycle
//   { "kind": "subscription", "push_token": <new>, "from": <old>, "to": <new> }
//   Note: push_token (snake_case) is binding:"required" on the backend. device_id is NOT
//   a field of the lifecycle request and must not be sent (contract-minimal payload).
//   Response 200 {"success":true} — SILENT best-effort; SDK enqueues via EspressoStore.
//
// forceRefresh():
//   Clears lastToken from the store. Called during logout so the next APNs token
//   delivery is treated as a fresh registration rather than an idempotent re-register.
//
// Interaction with 410 reaping:
//   Unregistered/410/BadDeviceToken/DeviceTokenNotForTopic. The soft-delete fires a
//   "bounced" webhook. The row is NOT hard-deleted.
//   Client-side unregister (POST /v1/devices/unregister) anonymises the old row
//   (sets user_id=NULL) for the case where the server has NOT yet reaped the token —
//   e.g. an iCloud restore where the device gets a new APNs token before any push was
//   sent that would have triggered a 410.
//
// Contract:
//   - POST /v1/devices/unregister (camelCase pushToken)
//   - POST /v1/devices/lifecycle (kind field, snake_case push_token; no device_id)
//   - recordLifecycle → SILENT best-effort; register/unregister → THROW (surface via onError)
//   - Persist last-seen token + explicit replace on rotation

import Foundation

// MARK: - TokenRefreshObserver

/// Handles APNs token delivery and rotation.
///
/// Encapsulates the "explicit replace" strategy: when the token changes,
/// the old token is explicitly unregistered before the new one is registered.
/// This prevents stale rows in the backend `push_tokens` table in cases where
/// server-side 410 reaping has not yet run.
///
/// All three registration paths (idempotent re-register, first register, rotation)
/// persist the current token via `store.setLastToken(_:)`.
struct TokenRefreshObserver: Sendable {

    // MARK: Dependencies

    let devices: EspressoNotifyDevices
    let store: EspressoStore
    let deviceId: String
    /// Optional error handler. Called when register or unregister throws.
    /// APNsProvider.handleDidRegister is silent at the AppDelegate level, but errors must still
    /// be surfaced for observability. Mirror the pattern of APNsProvider.handleDidRegister's
    /// fallback path: `catch { onError?(error) }`.
    let onError: (@Sendable (Error) -> Void)?

    // MARK: Init

    init(
        devices: EspressoNotifyDevices,
        store: EspressoStore,
        deviceId: String,
        onError: (@Sendable (Error) -> Void)? = nil
    ) {
        self.devices  = devices
        self.store    = store
        self.deviceId = deviceId
        self.onError  = onError
    }

    // MARK: - onApnsToken

    /// Process an APNs token delivered by the system.
    ///
    /// Called from `APNsProvider.handleDidRegister(deviceToken:)` after hex-encoding.
    ///
    /// - Same token as `store.lastToken`: idempotent re-register (refreshes last_seen on backend).
    ///   No unregister call, no lifecycle event.
    /// - No prior token: register only. No unregister, no lifecycle event.
    /// - Different token with known prior: `unregister(old)` → `register(new)` →
    ///   `recordLifecycle("subscription", old, new)`.
    ///
    /// All paths persist `hex` as the new `store.lastToken`.
    ///
    /// Errors from `register` and `unregister` are forwarded to `onError` for observability
    /// (register/unregister THROW). The AppDelegate path is inherently
    /// silent (no throw propagation), but errors reach `onError` so the host app can log them.
    ///
    /// - Parameter hex: Lowercase hex-encoded APNs device token.
    func onApnsToken(_ hex: String) async {
        // A project that sends through Firebase registers the FCM token, not this APNs one: the
        // backend refuses an APNs hex token as `fcm`. The app hands the APNs token to Firebase and
        // the FCM bridge reports the FCM token through `onToken(_:provider:)`.
        if devices.provider == .fcm { return }
        await onToken(hex, provider: .apns)
    }

    /// A push token of `provider` was delivered (the APNs token, or an FCM registration token
    /// handed over by `EspressoNotifyFCM`). Same rotation logic for both.
    func onToken(_ hex: String, provider: EspressoProvider) async {
        // Without the consent the app asked for, nothing is sent and
        // nothing is stored. The token is held in memory; `registerHeldToken` registers it when
        // `setConsentGiven(true)` runs, in this same session.
        // The same while the app opted out with `disableSDK()`: `enableSDK()` registers it.
        if await store.communicationBlocked {
            await store.holdTokenForConsent(hex, provider: provider)
            return
        }

        let old = await store.lastToken

        if old == hex {
            // Token unchanged — idempotent re-register to refresh last_seen on backend.
            // No unregister, no lifecycle event.
            do {
                _ = try await devices.register(token: hex, provider: provider)
            } catch {
                EspressoLog.error("registering the unchanged token failed: \(EspressoLog.describe(error))")
                onError?(error)
            }
        } else if let old, old != hex {
            await rotate(from: old, to: hex, provider: provider)
        } else {
            // No prior token — first registration.
            do {
                _ = try await devices.register(token: hex, provider: provider)
            } catch {
                EspressoLog.error("first token registration failed: \(EspressoLog.describe(error))")
                onError?(error)
            }
        }
        // `register` stores the token once the server has it. A token the server never got is not
        // stored here, so the next delivery (the next launch) rotates again instead of believing
        // the new token is registered.
    }

    // MARK: - rotate

    /// The token changed: register the new one, identify the user on it, and
    /// only then record the `subscription` event.
    ///
    /// 1. The user (and the identity token the server accepted) is read from the store only once the
    ///    new token is registered: a logout (`unregister`, `forgetDevice`, `wipeLocalData`) or an
    ///    `identify` of another user that came while the calls were on their way wins, so the user who
    ///    left is never identified again on the new token, nor with their token. A failed release
    ///    does not change the stored user.
    /// 2. The old token is released on the server, best-effort: a 404 or a 500 there never
    ///    stops the rotation, and nothing changes on the device.
    /// 3. The new token is registered with the body `register` builds (device id, versions, time
    ///    zone, language, `sdk`, signing key); `register` retries a failure that can pass.
    /// 4. Only when the server has the new token: the stored user is identified on it (the token
    ///    registered alone is anonymous, so a personalized send by external id would miss it),
    ///    then `subscription` is recorded. The server answers 404 `token_not_found` to an identify
    ///    or an event of a token it does not hold, so neither goes before the register.
    private func rotate(from old: String, to hex: String, provider: EspressoProvider) async {
        do {
            try await devices.releaseToken(old)
        } catch {
            EspressoLog.error("releasing the old token failed: \(EspressoLog.describe(error))")
            onError?(error)
        }

        do {
            _ = try await devices.register(token: hex, provider: provider)
        } catch {
            EspressoLog.error("registering the new token failed: \(EspressoLog.describe(error))")
            onError?(error)
            return
        }

        // The identity of now, not the one of the start of the rotation (step 1). An expired stored token is
        // renewed once by the provider.
        do {
            try await devices.identifyStoredUser()
        } catch {
            // The next rotation or launch tries again; the device is registered either way.
            EspressoLog.error("identifying the user on the new token failed: \(EspressoLog.describe(error))")
            onError?(error)
        }

        await recordLifecycle(kind: "subscription", old: old, new: hex)
    }

    // MARK: - registerHeldToken

    /// Register the token that arrived while consent was missing. Called when consent is given;
    /// does nothing when no token was held.
    func registerHeldToken() async {
        // Still blocked (consent given but the SDK disabled, or the reverse): keep holding it.
        if await store.communicationBlocked { return }
        guard let held = await store.takeTokenHeldForConsent() else { return }
        await onToken(held.token, provider: held.provider)
    }

    // MARK: - recordLifecycle

    /// Enqueue a lifecycle event (SILENT — never throws).
    ///
    /// Deduplication is enforced via `store.shouldRecord`: the same (kind, old, new) triple
    /// is only enqueued once per process lifetime, preventing double-fire of
    /// `didRegisterForRemoteNotificationsWithDeviceToken` from creating duplicate events.
    ///
    /// Payload:
    /// ```json
    /// { "kind": "<kind>", "push_token": "<new>", "from": "<old>", "to": "<new>" }
    /// ```
    ///
    /// Notes:
    /// - `push_token` (snake_case) is `binding:"required"` on the backend; omitting it causes
    ///   HTTP 400 and EspressoStore classifies 400 as terminal → event dropped silently.
    /// - `device_id` is NOT a field of the lifecycle request; excluded for contract-minimal payload.
    /// - `JSONEncoder` with `.sortedKeys` is used instead of `JSONSerialization([String:Any])` to
    ///   guarantee deterministic key ordering for byte-exact dedup in `EspressoStore.enqueue`.
    ///
    /// - Parameters:
    ///   - kind:  Lifecycle event type: "subscription", "permission", or "identity".
    ///   - old:   Previous value (token, permission state, or user ID). Nil on first install.
    ///   - new:   New value.
    func recordLifecycle(kind: String, old: String?, new: String?) async {
        // Dedup: only record each (kind, old, new) triple once per process lifetime.
        guard await store.shouldRecord(kind, old, new) else { return }

        // Use a Codable struct + JSONEncoder(.sortedKeys) for deterministic key ordering.
        // JSONSerialization([String:Any]) does NOT guarantee stable key ordering, which breaks
        // byte-exact dedup in EspressoStore.enqueue (noted in store line 326-327).
        struct LifecyclePayload: Encodable {
            let event_id: String    // unique per event: a retry from the queue is counted once
            let kind: String
            let push_token: String  // snake_case — backend binding:"required"
            let from: String?
            let to: String?
        }

        let payload = LifecyclePayload(
            event_id: EventID.make(),
            kind: kind,
            push_token: new ?? "",
            from: old,
            to: new
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        guard let body = try? encoder.encode(payload) else { return }

        // Enqueue as silent best-effort.
        await store.enqueue(endpoint: "/v1/devices/lifecycle", body: body)
    }

    // MARK: - forceRefresh

    /// Clear the stored last-seen token.
    ///
    /// Call during logout so the next APNs token delivery is treated as a
    /// fresh first-registration rather than an idempotent re-register.
    func forceRefresh() async {
        await store.setLastToken(nil)
    }
}
